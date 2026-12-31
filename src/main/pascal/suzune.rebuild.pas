unit Suzune.Rebuild;

// Suzune.Rebuild
// ==============
// Online and background index rebuilds.
//
// A regular RebuildIndex holds the single writer transaction for the whole
// scan. The online path instead:
//
//   1. registers a shadow tree in the index definition (Begin);
//   2. scans documents in batches, each batch in its own short write
//      transaction, while every writer maintains both the old tree and the
//      shadow tree;
//   3. atomically swaps the shadow root into the definition when the scan
//      reaches the end of the collection.
//
// The wrapper functions below manage their own transactions and therefore
// must not be called while the calling thread already holds a write
// transaction on the database. They can be driven manually (Begin/Advance/
// Abort), or launched as a background thread through StartIndexRebuild /
// StartIndexRebuilds. If Advance fails (for example on a unique-key
// violation), it removes the active rebuild state before propagating the
// error, leaving the old index intact. Advance raises ESuzuneStateError when
// no rebuild is active or when the optional expected token belongs to a
// different attempt; the background job therefore reports failure if its
// rebuild is aborted or superseded elsewhere. Each Begin allocates a fresh
// attempt token; pass it to Advance/Abort (or use the ...Token variants) to
// prevent one driver from advancing or aborting another's rebuild.
// StartIndexRebuild/StartIndexRebuilds accept an optional batch size and an
// optional inter-batch delay in milliseconds; a delay lets other writers run
// between batches.
//
// A background job holds a reference to the database and is registered with
// it: Close raises while a job is registered. Call Wait()/WaitFor() (or
// Cancel, then Wait) before closing the database. Waiting while holding a
// write transaction would deadlock, because the job needs the writer lock to
// make progress.
//
// If the process exits without finishing a rebuild, the next writable
// collection open recognizes the old session id in the index definition,
// frees the orphaned shadow tree and clears the rebuild state.
// A manually begun rebuild stays active until it is completed, aborted,
// superseded by a synchronous rebuild or DropIndex, or the session ends and
// a later writable open cleans up its state.

interface

uses
  SysUtils, Classes, Suzune.Errors, Suzune.Database, Suzune.Catalog,
  Suzune.Collection;

type
  // A background worker that rebuilds one or more indexes of a collection.
  // Keep a strong reference to the job until Wait()/WaitFor() returns.
  TSuzuneIndexRebuildJob = class(TThread)
  private
    FDatabase: TSuzuneDatabase;
    FCollection: string;
    FIndexNames: TStringArray;
    FBatchSize: Int;
    FBatchDelayMs: Int;
    FCompleted: Boolean;
    FCanceled: Boolean;
    FErrorMessage: string;
    FScanned: Int;
    FCurrentIndex: string;
    constructor Create(ADatabase: TSuzuneDatabase;
      const ACollection: string; const AIndexNames: TStringArray;
      ABatchSize, ABatchDelayMs: Int);
  protected
    procedure Execute(); override;
  public
    // Ask the worker to stop after its current batch. It cleans up the
    // shadow tree before exiting.
    procedure Cancel();
    // Wait for the worker and return True when every target index rebuilt
    // successfully.
    function Wait(): Boolean;
    function TargetCount(): Int;
    function TargetName(AIndex: Int): string;

    property CollectionName: string read FCollection;
    property BatchSize: Int read FBatchSize;
    property BatchDelayMs: Int read FBatchDelayMs;
    property Completed: Boolean read FCompleted;
    property Canceled: Boolean read FCanceled;
    property ErrorMessage: string read FErrorMessage;
    property ScannedDocuments: Int read FScanned;
  end;

// Transaction-owning primitives. They must be called when no write
// transaction is active on ADatabase.
function BeginOnlineIndexRebuild(ADatabase: TSuzuneDatabase;
  const ACollection, AIndex: string): Boolean;
// Same as BeginOnlineIndexRebuild but returns the attempt token. Pass the
// token to Advance/Abort to make ownership explicit in multi-driver use.
function BeginOnlineIndexRebuildToken(ADatabase: TSuzuneDatabase;
  const ACollection, AIndex: string; out AToken: Int64): Boolean;
function AdvanceOnlineIndexRebuild(ADatabase: TSuzuneDatabase;
  const ACollection, AIndex: string; ABatchSize: Int;
  out ADone: Boolean; AExpectedToken: Int64 = 0): Int;
procedure AbortOnlineIndexRebuild(ADatabase: TSuzuneDatabase;
  const ACollection, AIndex: string; AExpectedToken: Int64 = 0);

function StartIndexRebuild(ADatabase: TSuzuneDatabase;
  const ACollection, AIndex: string;
  ABatchSize: Int = 100; ABatchDelayMs: Int = 0): TSuzuneIndexRebuildJob;
function StartIndexRebuilds(ADatabase: TSuzuneDatabase;
  const ACollection: string;
  ABatchSize: Int = 100; ABatchDelayMs: Int = 0): TSuzuneIndexRebuildJob;

implementation

function BeginOnlineIndexRebuildToken(ADatabase: TSuzuneDatabase;
  const ACollection, AIndex: string; out AToken: Int64): Boolean;
var
  Tx: TSuzuneTransaction;
  Cat: TSuzuneCatalog;
  Def: TTableDef;
  Col: TSuzuneCollection;
begin
  AToken := 0;
  Tx := ADatabase.BeginWrite();
  try
    Cat := TSuzuneCatalog.Create(Tx);
    if not Cat.FindCollection(ACollection, Def) then
      raise ESuzuneError.Create('Collection not found: ' + ACollection);
    Col := TSuzuneCollection.Create(Tx, Cat, Def);
    Result := Col.BeginOnlineRebuildToken(AIndex, AToken);
    Tx.Commit();
  finally
    Tx.Rollback();
  end;
end;

function BeginOnlineIndexRebuild(ADatabase: TSuzuneDatabase;
  const ACollection, AIndex: string): Boolean;
var
  Token: Int64;
begin
  Result := BeginOnlineIndexRebuildToken(ADatabase, ACollection, AIndex,
    Token);
end;

function AdvanceOnlineIndexRebuild(ADatabase: TSuzuneDatabase;
  const ACollection, AIndex: string; ABatchSize: Int;
  out ADone: Boolean; AExpectedToken: Int64 = 0): Int;
var
  Tx: TSuzuneTransaction;
  Cat: TSuzuneCatalog;
  Def: TTableDef;
  Col: TSuzuneCollection;
begin
  if ABatchSize <= 0 then
    raise ESuzuneError.Create('Rebuild batch size must be positive');
  try
    Tx := ADatabase.BeginWrite();
    try
      Cat := TSuzuneCatalog.Create(Tx);
      if not Cat.FindCollection(ACollection, Def) then
        raise ESuzuneError.Create('Collection not found: ' + ACollection);
      Col := TSuzuneCollection.Create(Tx, Cat, Def);
      Result := Col.AdvanceOnlineRebuildToken(AIndex, ABatchSize,
        AExpectedToken, ADone);
      Tx.Commit();
    finally
      Tx.Rollback();
    end;
  except
    on E: Exception do
    begin
      // A failed advance must not leave a half-built rebuild active. Abort
      // the remaining state in a fresh transaction; if this transaction's
      // failure was unrelated (for example a missing collection), Abort
      // simply finds nothing to clean up.
      try
        AbortOnlineIndexRebuild(ADatabase, ACollection, AIndex,
          AExpectedToken);
      except
      end;
      raise;
    end;
  end;
end;

procedure AbortOnlineIndexRebuild(ADatabase: TSuzuneDatabase;
  const ACollection, AIndex: string; AExpectedToken: Int64 = 0);
var
  Tx: TSuzuneTransaction;
  Cat: TSuzuneCatalog;
  Def: TTableDef;
  Col: TSuzuneCollection;
begin
  Tx := ADatabase.BeginWrite();
  try
    Cat := TSuzuneCatalog.Create(Tx);
    if not Cat.FindCollection(ACollection, Def) then
      raise ESuzuneError.Create('Collection not found: ' + ACollection);
    Col := TSuzuneCollection.Create(Tx, Cat, Def);
    Col.AbortOnlineRebuildToken(AIndex, AExpectedToken);
    Tx.Commit();
  finally
    Tx.Rollback();
  end;
end;

constructor TSuzuneIndexRebuildJob.Create(ADatabase: TSuzuneDatabase;
  const ACollection: string; const AIndexNames: TStringArray;
  ABatchSize, ABatchDelayMs: Int);
begin
  inherited Create(True);
  FDatabase := ADatabase;
  FCollection := ACollection;
  FIndexNames := AIndexNames;
  FBatchSize := ABatchSize;
  FBatchDelayMs := ABatchDelayMs;
  FCompleted := False;
  FCanceled := False;
  FErrorMessage := '';
  FScanned := 0;
  FCurrentIndex := '';
end;

procedure TSuzuneIndexRebuildJob.Cancel();
begin
  Terminate();
end;

function TSuzuneIndexRebuildJob.Wait(): Boolean;
begin
  WaitFor();
  Result := FCompleted;
end;

function TSuzuneIndexRebuildJob.TargetCount(): Int;
begin
  Result := Length(FIndexNames);
end;

function TSuzuneIndexRebuildJob.TargetName(AIndex: Int): string;
begin
  Result := FIndexNames[AIndex];
end;

procedure TSuzuneIndexRebuildJob.Execute();
var
  I, Batch: Int;
  Done: Boolean;
  Started: Boolean;
  Token: Int64;
  Pause: TEvent;
begin
  try
    Pause := TEvent.Create(True, False);
    for I := 0 to High(FIndexNames) do
    begin
      FCurrentIndex := FIndexNames[I];
      Started := False;
      Token := 0;
      if Terminated then
      begin
        FCanceled := True;
        Exit;
      end;

      try
        Started := BeginOnlineIndexRebuildToken(FDatabase, FCollection,
          FIndexNames[I], Token);
        if not Started then
          raise ESuzuneError.Create('Index not found: ' + FIndexNames[I]);
        if Token = 0 then
        begin
          Started := False;
          raise ESuzuneError.Create(
            'Index rebuild state was cleared before it started: ' +
            FIndexNames[I]);
        end;

        repeat
          if Terminated then
          begin
            FCanceled := True;
            AbortOnlineIndexRebuild(FDatabase, FCollection, FIndexNames[I],
              Token);
            Exit;
          end;
          Done := False;
          Batch := AdvanceOnlineIndexRebuild(FDatabase, FCollection,
            FIndexNames[I], FBatchSize, Done, Token);
          Inc(FScanned, Batch);
          if (not Done) and (FBatchDelayMs > 0) then
            Pause.WaitFor(UInt32(FBatchDelayMs));
        until Done;
      except
        on E: Exception do
        begin
          FErrorMessage := E.Message;
          if Started then
            try
              AbortOnlineIndexRebuild(FDatabase, FCollection,
                FIndexNames[I], Token);
            except
            end;
          Exit;
        end;
      end;
    end;
    FCompleted := True;
  finally
    FDatabase.UnregisterBackgroundJob();
  end;
end;

function StartIndexRebuild(ADatabase: TSuzuneDatabase;
  const ACollection, AIndex: string;
  ABatchSize: Int = 100; ABatchDelayMs: Int = 0): TSuzuneIndexRebuildJob;
var
  Names: TStringArray;
begin
  if ABatchSize <= 0 then
    raise ESuzuneError.Create('Rebuild batch size must be positive');
  if ABatchDelayMs < 0 then
    raise ESuzuneError.Create('Rebuild batch delay must not be negative');
  SetLength(Names, 1);
  Names[0] := AIndex;
  Result := TSuzuneIndexRebuildJob.Create(ADatabase, ACollection, Names,
    ABatchSize, ABatchDelayMs);
  ADatabase.RegisterBackgroundJob();
  try
    Result.Start();
  except
    ADatabase.UnregisterBackgroundJob();
    raise;
  end;
end;

function StartIndexRebuilds(ADatabase: TSuzuneDatabase;
  const ACollection: string;
  ABatchSize: Int = 100; ABatchDelayMs: Int = 0): TSuzuneIndexRebuildJob;
var
  Tx: TSuzuneTransaction;
  Cat: TSuzuneCatalog;
  Def: TTableDef;
  Col: TSuzuneCollection;
  Defs: TIndexDefArray;
  Names: TStringArray;
  I: Int;
begin
  if ABatchSize <= 0 then
    raise ESuzuneError.Create('Rebuild batch size must be positive');
  if ABatchDelayMs < 0 then
    raise ESuzuneError.Create('Rebuild batch delay must not be negative');
  Tx := ADatabase.BeginRead();
  try
    Cat := TSuzuneCatalog.Create(Tx);
    if not Cat.FindCollection(ACollection, Def) then
      raise ESuzuneError.Create('Collection not found: ' + ACollection);
    Col := TSuzuneCollection.Create(Tx, Cat, Def);
    Defs := Col.IndexDefinitions();
    SetLength(Names, Length(Defs));
    for I := 0 to High(Defs) do
      Names[I] := Defs[I].Name;
  finally
    Tx.Rollback();
  end;

  Result := TSuzuneIndexRebuildJob.Create(ADatabase, ACollection, Names,
    ABatchSize, ABatchDelayMs);
  ADatabase.RegisterBackgroundJob();
  try
    Result.Start();
  except
    ADatabase.UnregisterBackgroundJob();
    raise;
  end;
end;

end.
