unit Suzune.Environment.Test;

// Milestone 5 tests: shared in-process environment, connection handles,
// read-only opens, cross-process advisory locks, busy timeouts, automatic and
// background checkpointing, WAL limits, and concurrent readers/writers.

interface

uses
  SysUtils, Classes, DateUtils, IO.Channels, IO.Process, blaise.testing,
  Suzune.Types, Suzune.Page, Suzune.Errors, Suzune.Database,
  Suzune.Catalog, Suzune.Collection;

type
  TSuzuneWriteAttemptThread = class(TThread)
  private
    FConn: TSuzuneConnection;
  public
    Acquired: Boolean;
    Busy: Boolean;
    Failed: Boolean;
    ErrorMessage: string;
    constructor Create(AConn: TSuzuneConnection);
  protected
    procedure Execute(); override;
  end;

  TSuzuneLockHoldThread = class(TThread)
  private
    FPath: string;
    FHoldMs: Int;
    FChannel: TFileChannel;
  public
    Ready: TEvent;
    Done: TEvent;
    Locked: Boolean;
    constructor Create(const APath: string; AHoldMs: Int);
  protected
    procedure Execute(); override;
  end;

  TSuzuneStressReaderThread = class(TThread)
  private
    FConn: TSuzuneConnection;
    FIterations: Int;
    FStart: TEvent;
  public
    Failed: Boolean;
    ErrorMessage: string;
    Checks: Int;
    MinSeen: Int;
    MaxSeen: Int;
    constructor Create(AConn: TSuzuneConnection; AIterations: Int;
      AStart: TEvent);
  protected
    procedure Execute(); override;
  end;

  TSuzuneStressWriterThread = class(TThread)
  private
    FConn: TSuzuneConnection;
    FPrefix: string;
    FIterations: Int;
    FStart: TEvent;
  public
    Failed: Boolean;
    ErrorMessage: string;
    Inserted: Int;
    constructor Create(AConn: TSuzuneConnection; const APrefix: string;
      AIterations: Int; AStart: TEvent);
  protected
    procedure Execute(); override;
  end;

  TSuzuneOpenAttemptThread = class(TThread)
  private
    FPath: string;
    FOptions: TSuzuneDatabaseOptions;
  public
    Started: TEvent;
    Succeeded: Boolean;
    Failed: Boolean;
    ErrorMessage: string;
    constructor Create(const APath: string;
      const AOptions: TSuzuneDatabaseOptions);
  protected
    procedure Execute(); override;
  end;

  TSuzuneEnvironmentTest = class(TTestCase)
  private
    FPath: string;
    FWalPath: string;
    FMarkerPath: string;
    FReleasePath: string;
    procedure DeleteDatabaseFiles();
    procedure WritePageValue(ADb: TSuzuneDatabase; APageNo: TPageNo;
      AValue: Byte);
    function ReadPageValue(ADb: TSuzuneDatabase; APageNo: TPageNo): Byte;
    function ReadPageByte(ATx: TSuzuneTransaction; APageNo: TPageNo): Byte;
    procedure WritePageByte(ATx: TSuzuneTransaction; APageNo: TPageNo;
      AValue: Byte);
    procedure CreateStressCollection(ADb: TSuzuneDatabase);
    function ReadOnlyOptions(): TSuzuneDatabaseOptions;
    function WriterOptions(ABusyTimeoutMs: Int): TSuzuneDatabaseOptions;
    procedure ExpectBusy(AProc: TAssertProc; const AMsg: string);
    procedure ExpectStateError(AProc: TAssertProc; const AMsg: string);
    procedure ExpectCorrupt(AProc: TAssertProc; const AMsg: string);
  protected
    procedure SetUp(); override;
    procedure TearDown(); override;
  published
    procedure TestSharedEnvironmentAndCanonicalPath();
    procedure TestCheckpointRespectsTransactions();
    procedure TestConnectionCheckpointAndBackgroundOptions();
    procedure TestDatabaseCloseWithWriteTransaction();
    procedure TestWalLimitAllowsEmptyWal();
    procedure TestReadOnlyWALRecoveryDoesNotTruncate();
    procedure TestInvalidDatabaseFiles();
    procedure TestOpenOfBusyPathDoesNotBlockOtherPaths();
    procedure TestConnectionHandlesAndSnapshots();
    procedure TestConnectionCloseGuards();
    procedure TestReadOnlyEnvironmentAndWAL();
    procedure TestAdvisoryLockCoordination();
    procedure TestCrossProcessAdvisoryLock();
    procedure TestBusyTimeoutWaitsAndFails();
    procedure TestAutoCheckpoint();
    procedure TestWalLimitAndCheckpointBackpressure();
    procedure TestBackgroundCheckpoint();
    procedure TestManyReadersAndContendingWriters();
  end;

implementation

constructor TSuzuneOpenAttemptThread.Create(const APath: string;
  const AOptions: TSuzuneDatabaseOptions);
begin
  inherited Create(True);
  FPath := APath;
  FOptions := AOptions;
  Started := TEvent.Create(True, False);
  Succeeded := False;
  Failed := False;
  ErrorMessage := '';
end;

procedure TSuzuneOpenAttemptThread.Execute();
var
  Db: TSuzuneDatabase;
begin
  Started.SetEvent();
  try
    Db := TSuzuneDatabase.CreateWithOptions(FPath, FOptions);
    try
      Succeeded := True;
    finally
      Db.Close();
    end;
  except
    on E: Exception do
    begin
      Failed := True;
      ErrorMessage := E.ClassName + ': ' + E.Message;
    end;
  end;
end;

procedure WaitMs(AMs: Int);
var
  E: TEvent;
begin
  E := TEvent.Create(True, False);
  E.WaitFor(UInt32(AMs));
end;

{ ---- worker threads ------------------------------------------------------- }

constructor TSuzuneWriteAttemptThread.Create(AConn: TSuzuneConnection);
begin
  inherited Create(True);
  FConn := AConn;
  Acquired := False;
  Busy := False;
  Failed := False;
  ErrorMessage := '';
end;

procedure TSuzuneWriteAttemptThread.Execute();
var
  Tx: TSuzuneTransaction;
begin
  try
    Tx := FConn.BeginWrite();
    Acquired := True;
    Tx.Rollback();
  except
    on E: ESuzuneBusyError do
    begin
      Busy := True;
      Failed := True;
      ErrorMessage := E.Message;
    end;
    on E: Exception do
    begin
      Failed := True;
      ErrorMessage := E.ClassName + ': ' + E.Message;
    end;
  end;
end;

constructor TSuzuneLockHoldThread.Create(const APath: string; AHoldMs: Int);
begin
  inherited Create(True);
  FPath := APath;
  FHoldMs := AHoldMs;
  FChannel := nil;
  Ready := TEvent.Create(True, False);
  Done := TEvent.Create(True, False);
  Locked := False;
end;

procedure TSuzuneLockHoldThread.Execute();
var
  Wait: TEvent;
begin
  try
    try
      FChannel := TFileChannel.Create(FPath, caReadWrite, cdOpenExisting);
      Locked := FChannel.TryLock(True);
    except
      Locked := False;
    end;
    Ready.SetEvent();
    Wait := TEvent.Create(True, False);
    Wait.WaitFor(UInt32(FHoldMs));
    try
      if FChannel <> nil then
      begin
        if Locked then
          FChannel.Unlock();
        FChannel.Close();
      end;
    except
    end;
    Done.SetEvent();
  except
  end;
end;

constructor TSuzuneStressReaderThread.Create(AConn: TSuzuneConnection;
  AIterations: Int; AStart: TEvent);
begin
  inherited Create(True);
  FConn := AConn;
  FIterations := AIterations;
  FStart := AStart;
  Failed := False;
  ErrorMessage := '';
  Checks := 0;
  MinSeen := MaxInt;
  MaxSeen := -1;
end;

procedure TSuzuneStressReaderThread.Execute();
var
  I, C1, C2: Int;
  Tx: TSuzuneTransaction;
  Cat: TSuzuneCatalog;
  Def: TTableDef;
  Col: TSuzuneCollection;
begin
  try
    FStart.WaitFor(INFINITE);
    for I := 0 to FIterations - 1 do
    begin
      Tx := FConn.BeginRead();
      try
        Cat := TSuzuneCatalog.Create(Tx);
        if not Cat.FindCollection('stress', Def) then
          raise ESuzuneError.Create('stress collection not found');
        Col := TSuzuneCollection.Create(Tx, Cat, Def);
        C1 := Col.Count('{}');
        if (C1 < 5) or (C1 > 25) then
          raise ESuzuneError.Create('reader saw an impossible count: ' +
            IntToStr(C1));
        if C1 < MinSeen then MinSeen := C1;
        if C1 > MaxSeen then MaxSeen := C1;
        WaitMs(2);
        C2 := Col.Count('{}');
        if C1 <> C2 then
          raise ESuzuneError.Create('snapshot changed inside a read: ' +
            IntToStr(C1) + ' vs ' + IntToStr(C2));
        Inc(Checks);
      finally
        Tx.Rollback();
      end;
    end;
  except
    on E: Exception do
    begin
      Failed := True;
      ErrorMessage := E.ClassName + ': ' + E.Message;
    end;
  end;
end;

constructor TSuzuneStressWriterThread.Create(AConn: TSuzuneConnection;
  const APrefix: string; AIterations: Int; AStart: TEvent);
begin
  inherited Create(True);
  FConn := AConn;
  FPrefix := APrefix;
  FIterations := AIterations;
  FStart := AStart;
  Failed := False;
  ErrorMessage := '';
  Inserted := 0;
end;

procedure TSuzuneStressWriterThread.Execute();
var
  I: Int;
  Tx: TSuzuneTransaction;
  Cat: TSuzuneCatalog;
  Def: TTableDef;
  Col: TSuzuneCollection;
begin
  try
    FStart.WaitFor(INFINITE);
    for I := 0 to FIterations - 1 do
    begin
      Tx := FConn.BeginWrite();
      try
        Cat := TSuzuneCatalog.Create(Tx);
        if not Cat.FindCollection('stress', Def) then
          raise ESuzuneError.Create('stress collection not found');
        Col := TSuzuneCollection.Create(Tx, Cat, Def);
        Col.InsertOne('{"_id":"' + FPrefix + IntToStr(I) + '","n":' +
          IntToStr(I) + '}');
        Tx.Commit();
        Inc(Inserted);
      finally
        Tx.Rollback();
      end;
    end;
  except
    on E: Exception do
    begin
      Failed := True;
      ErrorMessage := E.ClassName + ': ' + E.Message;
    end;
  end;
end;

{ ---- test helpers --------------------------------------------------------- }

procedure TSuzuneEnvironmentTest.SetUp();
begin
  FPath := GetCurrentDir() + DirectorySeparator + 'suzune_env_test_' +
    IntToStr(GetProcessID()) + '.db';
  FWalPath := FPath + '-wal';
  FMarkerPath := FPath + '.lockready';
  FReleasePath := FPath + '.lockrelease';
  DeleteDatabaseFiles();
end;

procedure TSuzuneEnvironmentTest.TearDown();
begin
  DeleteDatabaseFiles();
end;

procedure TSuzuneEnvironmentTest.DeleteDatabaseFiles();
begin
  if FileExists(FPath) then
    DeleteFile(FPath);
  if FileExists(FWalPath) then
    DeleteFile(FWalPath);
  if FileExists(FMarkerPath) then
    DeleteFile(FMarkerPath);
  if FileExists(FReleasePath) then
    DeleteFile(FReleasePath);
end;

function TSuzuneEnvironmentTest.ReadOnlyOptions(): TSuzuneDatabaseOptions;
begin
  Result := DefaultDatabaseOptions();
  Result.ReadOnly := True;
  Result.CreateIfMissing := False;
  Result.BusyTimeoutMs := 0;
end;

function TSuzuneEnvironmentTest.WriterOptions(ABusyTimeoutMs: Int):
  TSuzuneDatabaseOptions;
begin
  Result := DefaultDatabaseOptions();
  Result.BusyTimeoutMs := ABusyTimeoutMs;
end;

procedure TSuzuneEnvironmentTest.WritePageByte(ATx: TSuzuneTransaction;
  APageNo: TPageNo; AValue: Byte);
var
  Buf: TPageBuffer;
  Payload: TPagePayload;
begin
  FillByte(Payload, SizeOf(Payload), AValue);
  MakeDataPage(Buf, APageNo, Payload);
  ATx.WritePage(APageNo, Buf);
end;

function TSuzuneEnvironmentTest.ReadPageByte(ATx: TSuzuneTransaction;
  APageNo: TPageNo): Byte;
var
  Buf: TPageBuffer;
  Payload: TPagePayload;
begin
  ATx.ReadPage(APageNo, Buf);
  ExtractPayload(Buf, Payload);
  Result := Payload[0];
end;

procedure TSuzuneEnvironmentTest.WritePageValue(ADb: TSuzuneDatabase;
  APageNo: TPageNo; AValue: Byte);
var
  Tx: TSuzuneTransaction;
begin
  Tx := ADb.BeginWrite();
  try
    WritePageByte(Tx, APageNo, AValue);
    Tx.Commit();
  finally
    Tx.Rollback();
  end;
end;

function TSuzuneEnvironmentTest.ReadPageValue(ADb: TSuzuneDatabase;
  APageNo: TPageNo): Byte;
var
  Tx: TSuzuneTransaction;
begin
  Tx := ADb.BeginRead();
  try
    Result := ReadPageByte(Tx, APageNo);
  finally
    Tx.Rollback();
  end;
end;

procedure TSuzuneEnvironmentTest.CreateStressCollection(ADb: TSuzuneDatabase);
var
  Tx: TSuzuneTransaction;
  Cat: TSuzuneCatalog;
  Def: TTableDef;
  Col: TSuzuneCollection;
  I: Int;
begin
  Tx := ADb.BeginWrite();
  try
    Cat := TSuzuneCatalog.Create(Tx);
    Def := Cat.CreateCollection('stress');
    Col := TSuzuneCollection.Create(Tx, Cat, Def);
    for I := 0 to 4 do
      Col.InsertOne('{"_id":"init' + IntToStr(I) + '","n":' +
        IntToStr(I) + '}');
    Tx.Commit();
  finally
    Tx.Rollback();
  end;
end;

procedure TSuzuneEnvironmentTest.ExpectBusy(AProc: TAssertProc;
  const AMsg: string);
begin
  try
    AProc();
  except
    on E: ESuzuneBusyError do
      Exit;
    on E: Exception do
    begin
      Fail(AMsg + ': expected ESuzuneBusyError, got ' + E.ClassName +
        ': ' + E.Message);
      Exit;
    end;
  end;
  Fail(AMsg + ': expected ESuzuneBusyError, but no exception was raised');
end;

procedure TSuzuneEnvironmentTest.ExpectStateError(AProc: TAssertProc;
  const AMsg: string);
begin
  try
    AProc();
  except
    on E: ESuzuneStateError do
      Exit;
    on E: Exception do
    begin
      Fail(AMsg + ': expected ESuzuneStateError, got ' + E.ClassName +
        ': ' + E.Message);
      Exit;
    end;
  end;
  Fail(AMsg + ': expected ESuzuneStateError, but no exception was raised');
end;

procedure TSuzuneEnvironmentTest.ExpectCorrupt(AProc: TAssertProc;
  const AMsg: string);
begin
  try
    AProc();
  except
    on E: ESuzuneCorruptError do
      Exit;
    on E: Exception do
    begin
      Fail(AMsg + ': expected ESuzuneCorruptError, got ' + E.ClassName +
        ': ' + E.Message);
      Exit;
    end;
  end;
  Fail(AMsg + ': expected ESuzuneCorruptError, but no exception was raised');
end;

{ ---- tests ---------------------------------------------------------------- }

procedure TSuzuneEnvironmentTest.TestSharedEnvironmentAndCanonicalPath();
var
  Db1, Db2: TSuzuneDatabase;
  Alias: string;
begin
  Db1 := TSuzuneDatabase.Create(FPath);
  try
    Alias := GetCurrentDir() + DirectorySeparator + '.' + DirectorySeparator +
      ExtractFileName(FPath);
    Db2 := TSuzuneDatabase.Create(Alias, True);
    try
      AssertSame('same canonical environment', Db1, Db2);
      AssertEquals('legacy handles do not count as explicit connections',
        Int32(0), Int32(Db1.ConnectionCount));
      WritePageValue(Db1, 1, 41);
      AssertEquals('second handle sees the first handle commit', Int32(41),
        Int32(ReadPageValue(Db2, 1)));
      WritePageValue(Db2, 1, 42);
      AssertEquals('first handle sees the second handle commit', Int32(42),
        Int32(ReadPageValue(Db1, 1)));
      AssertEquals('explicit connection count unchanged', Int32(0),
        Int32(Db1.ConnectionCount));
    finally
      Db2.Close();
    end;
    AssertEquals('environment remains usable after one handle closes',
      Int32(42), Int32(ReadPageValue(Db1, 1)));
  finally
    Db1.Close();
  end;

  // After the last handle closes the environment is gone from the registry;
  // a later open creates a fresh environment and recovers committed data.
  Db1 := TSuzuneDatabase.Create(FPath);
  try
    AssertEquals('reopened database has committed data', Int32(42),
      Int32(ReadPageValue(Db1, 1)));
  finally
    Db1.Close();
  end;
end;

procedure TSuzuneEnvironmentTest.TestConnectionHandlesAndSnapshots();
var
  Db: TSuzuneDatabase;
  ConnA, ConnB, ConnRO: TSuzuneConnection;
  TxA, TxB, TxRO: TSuzuneTransaction;
  RO: TSuzuneConnectionOptions;
begin
  Db := TSuzuneDatabase.CreateWithOptions(FPath, WriterOptions(5000));
  try
    ConnA := Db.OpenConnection();
    ConnB := Db.OpenConnection();
    try
      AssertEquals('two connection handles', Int32(2),
        Int32(Db.ConnectionCount));
      TxA := ConnA.BeginWrite();
      try
        WritePageByte(TxA, 1, 10);
        TxA.Commit();
      finally
        TxA.Rollback();
      end;

      // A read snapshot on ConnA stays fixed while ConnB commits a change.
      TxA := ConnA.BeginRead();
      try
        AssertEquals('snapshot before ConnB commit', Int32(10),
          Int32(ReadPageByte(TxA, 1)));
        TxB := ConnB.BeginWrite();
        try
          WritePageByte(TxB, 1, 20);
          TxB.Commit();
        finally
          TxB.Rollback();
        end;
        AssertEquals('snapshot unchanged after another handle commits',
          Int32(10), Int32(ReadPageByte(TxA, 1)));
      finally
        TxA.Rollback();
      end;

      TxA := ConnA.BeginRead();
      try
        AssertEquals('new snapshot sees ConnB commit', Int32(20),
          Int32(ReadPageByte(TxA, 1)));
      finally
        TxA.Rollback();
      end;

      // A read-only connection can read but cannot write.
      RO := DefaultConnectionOptions();
      RO.ReadOnly := True;
      ConnRO := Db.OpenConnection(RO);
      try
        TxRO := ConnRO.BeginRead();
        try
          AssertEquals('read-only connection reads', Int32(20),
            Int32(ReadPageByte(TxRO, 1)));
        finally
          TxRO.Rollback();
        end;
        ExpectStateError(procedure begin ConnRO.BeginWrite(); end,
          'read-only connection rejects writes');
      finally
        ConnRO.Close();
      end;
    finally
      ConnA.Close();
      ConnB.Close();
    end;
  finally
    Db.Close();
  end;
end;

procedure TSuzuneEnvironmentTest.TestConnectionCloseGuards();
var
  Db: TSuzuneDatabase;
  Conn, ClosedConn: TSuzuneConnection;
  Tx: TSuzuneTransaction;
begin
  Db := TSuzuneDatabase.Create(FPath);
  try
    Conn := Db.OpenConnection();
    Tx := Conn.BeginRead();
    try
      ExpectStateError(procedure begin Conn.Close(); end,
        'connection with active transaction refuses to close');
    finally
      Tx.Rollback();
    end;
    // A connection with an active write transaction also refuses to close.
    Tx := Conn.BeginWrite();
    try
      ExpectStateError(procedure begin Conn.Close(); end,
        'connection with active write transaction refuses to close');
    finally
      Tx.Rollback();
    end;

    // The database itself refuses to close while a connection exists.
    ExpectStateError(procedure begin Db.Close(); end,
      'database with an open connection refuses to close');
    Conn.Close();

    // Operations on a closed connection report a state error.
    ClosedConn := Db.OpenConnection();
    ClosedConn.Close();
    ExpectStateError(procedure begin ClosedConn.BeginWrite(); end,
      'BeginWrite on a closed connection is rejected');
    ExpectStateError(procedure begin ClosedConn.BeginRead(); end,
      'BeginRead on a closed connection is rejected');
  finally
    Conn.Close();
    Db.Close();
  end;
end;

procedure TSuzuneEnvironmentTest.TestReadOnlyEnvironmentAndWAL();
var
  Db: TSuzuneDatabase;
  RO: TSuzuneDatabaseOptions;
  Tx: TSuzuneTransaction;
  ReadPageBuf: TPageBuffer;
begin
  // Commit data to the WAL, then reopen read-only so the read comes from the
  // WAL rather than the main database file.
  Db := TSuzuneDatabase.Create(FPath);
  try
    WritePageValue(Db, 1, 77);
    AssertTrue('writable environment has WAL frames', Db.FrameCount > 0);
  finally
    Db.Close();
  end;

  RO := ReadOnlyOptions();
  Db := TSuzuneDatabase.CreateWithOptions(FPath, RO);
  try
    AssertTrue('environment is read-only', Db.ReadOnly);
    AssertTrue('read-only environment sees WAL frames', Db.FrameCount > 0);
    AssertEquals('read-only read of WAL data', Int32(77),
      Int32(ReadPageValue(Db, 1)));
    Tx := Db.BeginRead();
    try
      ExpectStateError(procedure begin
        Tx.WritePage(1, ReadPageBuf);
      end, 'read-only transaction rejects WritePage');
      ExpectStateError(procedure begin Tx.AllocatePage(); end,
        'read-only transaction rejects AllocatePage');
      ExpectStateError(procedure begin Tx.FreePage(1); end,
        'read-only transaction rejects FreePage');
    finally
      Tx.Rollback();
    end;
    Tx := nil;
    ExpectStateError(procedure begin Db.BeginWrite(); end,
      'read-only environment rejects writes');
    ExpectStateError(procedure begin Db.Checkpoint(); end,
      'read-only environment rejects checkpoints');

    // Mixing a writable handle with an already read-only environment is an
    // error, with a clear state message instead of silently opening writable.
    ExpectStateError(procedure begin
      TSuzuneDatabase.CreateWithOptions(FPath, WriterOptions(0));
    end, 'writable open of a read-only environment fails');
  finally
    Db.Close();
  end;

  // A read-only open of a path that does not exist must not create files.
  ExpectStateError(procedure begin
    TSuzuneDatabase.CreateWithOptions(FPath + '.missing', RO);
  end, 'read-only open of missing database fails');
  AssertFalse('missing database was not created', FileExists(FPath + '.missing'));

  // Checkpoint the data into the main file, then remove the WAL. A read-only
  // open with no WAL file must still read the main database.
  Db := TSuzuneDatabase.Create(FPath);
  try
    AssertTrue('checkpoint succeeds', Db.Checkpoint());
    AssertEquals('WAL reset after checkpoint', Int32(0), Int32(Db.FrameCount));
  finally
    Db.Close();
  end;
  if FileExists(FWalPath) then
    DeleteFile(FWalPath);

  Db := TSuzuneDatabase.CreateWithOptions(FPath, RO);
  try
    AssertEquals('read-only open without WAL', Int32(77),
      Int32(ReadPageValue(Db, 1)));
  finally
    Db.Close();
  end;
end;

procedure TSuzuneEnvironmentTest.TestAdvisoryLockCoordination();
var
  Db: TSuzuneDatabase;
  Ch: TFileChannel;
  Holder: TSuzuneLockHoldThread;
  WOpts, RO: TSuzuneDatabaseOptions;
begin
  // Materialize a database and close it, leaving no in-process environment.
  Db := TSuzuneDatabase.Create(FPath);
  Db.Close();
  WOpts := WriterOptions(0);
  RO := ReadOnlyOptions();

  // An external exclusive lock blocks both writable and read-only opens.
  Ch := TFileChannel.Create(FPath, caReadWrite, cdOpenExisting);
  try
    AssertTrue('test channel acquired exclusive lock', Ch.TryLock(True));
    ExpectBusy(procedure begin
      TSuzuneDatabase.CreateWithOptions(FPath, WOpts);
    end, 'writable open blocked by external exclusive lock');
    ExpectBusy(procedure begin
      TSuzuneDatabase.CreateWithOptions(FPath, RO);
    end, 'read-only open blocked by external exclusive lock');
    Ch.Unlock();
  finally
    Ch.Close();
  end;

  // A writable environment holds an exclusive lock for its lifetime.
  Db := TSuzuneDatabase.Create(FPath);
  try
    Ch := TFileChannel.Create(FPath, caReadWrite, cdOpenExisting);
    try
      AssertFalse('environment blocks a second exclusive lock',
        Ch.TryLock(True));
      AssertFalse('environment blocks a shared lock too',
        Ch.TryLock(False));
    finally
      Ch.Close();
    end;
  finally
    Db.Close();
  end;

  // An external shared lock permits read-only opens but excludes a writer.
  Ch := TFileChannel.Create(FPath, caReadWrite, cdOpenExisting);
  try
    AssertTrue('test channel acquired shared lock', Ch.TryLock(False));
    ExpectBusy(procedure begin
      TSuzuneDatabase.CreateWithOptions(FPath, WOpts);
    end, 'writable open blocked by external shared lock');
    Db := TSuzuneDatabase.CreateWithOptions(FPath, RO);
    try
      AssertTrue('read-only open shares the flock', Db.ReadOnly);
    finally
      Db.Close();
    end;
    Ch.Unlock();
  finally
    Ch.Close();
  end;

  // The busy timeout retries until the other holder releases its lock.
  Holder := TSuzuneLockHoldThread.Create(FPath, 800);
  try
    Holder.Start();
    AssertTrue('holder ready', Holder.Ready.WaitFor(2000) = wrSignaled);
    AssertTrue('holder locked the database', Holder.Locked);
    Db := TSuzuneDatabase.CreateWithOptions(FPath, WriterOptions(2000));
    try
      AssertEquals('lock acquired after retry', Int32(0),
        Int32(ReadPageValue(Db, 1)));
    finally
      Db.Close();
    end;
    AssertTrue('holder released', Holder.Done.WaitFor(2000) = wrSignaled);
    Holder.WaitFor();
  finally
    Holder := nil;
  end;
end;

procedure TSuzuneEnvironmentTest.TestCrossProcessAdvisoryLock();
var
  Db: TSuzuneDatabase;
  Exe: string;
  ProcOut: TProcessOutput;
  Child: TSubprocess;
  Waited: Int;
  Code: Int32;
  WOpts: TSuzuneDatabaseOptions;
  RO: TSuzuneDatabaseOptions;
  ReleaseCh: TFileChannel;
begin
  Db := TSuzuneDatabase.Create(FPath);
  Db.Close();
  Exe := ExpandFileName(ParamStr(0));
  WOpts := WriterOptions(0);
  RO := ReadOnlyOptions();

  // With no environment open, another process can take the file lock.
  ProcOut := RunProcess(Exe, ['--try-file-lock', FPath, '1'], GetCurrentDir());
  AssertEquals('child can lock an idle database', Int32(0),
    Int32(ProcOut.ExitCode));

  // A writable environment holds an exclusive lock visible to another process.
  Db := TSuzuneDatabase.Create(FPath);
  try
    ProcOut := RunProcess(Exe, ['--try-file-lock', FPath, '1'], GetCurrentDir());
    AssertEquals('child cannot take an exclusive lock', Int32(3),
      Int32(ProcOut.ExitCode));
    ProcOut := RunProcess(Exe, ['--try-file-lock', FPath, '0'], GetCurrentDir());
    AssertEquals('child cannot take a shared lock either', Int32(3),
      Int32(ProcOut.ExitCode));
  finally
    Db.Close();
  end;

  // A read-only environment holds a shared lock: another process may also
  // take a shared lock, but not an exclusive one.
  Db := TSuzuneDatabase.CreateWithOptions(FPath, RO);
  try
    ProcOut := RunProcess(Exe, ['--try-file-lock', FPath, '1'], GetCurrentDir());
    AssertEquals('shared environment blocks another writer', Int32(3),
      Int32(ProcOut.ExitCode));
    ProcOut := RunProcess(Exe, ['--try-file-lock', FPath, '0'], GetCurrentDir());
    AssertEquals('shared environment allows another reader', Int32(0),
      Int32(ProcOut.ExitCode));
  finally
    Db.Close();
  end;

  // Another process holding the exclusive lock blocks this process's opens.
  // The child holds until we create the release marker, so a slow test run
  // cannot make the lock expire before the probes.
  if FileExists(FMarkerPath) then
    DeleteFile(FMarkerPath);
  if FileExists(FReleasePath) then
    DeleteFile(FReleasePath);
  Child := TSubprocess.Create(Exe);
  try
    Child.Args.Add('--hold-file-lock');
    Child.Args.Add(FPath);
    Child.Args.Add(FMarkerPath);
    Child.Args.Add(FReleasePath);
    Child.Args.Add('10000');
    Child.Start();
    Child.CloseInput();
    Waited := 0;
    while (not FileExists(FMarkerPath)) and (Waited < 500) do
    begin
      WaitMs(10);
      Inc(Waited);
    end;
    AssertTrue('child process acquired the database lock',
      FileExists(FMarkerPath));
    ExpectBusy(procedure begin
      TSuzuneDatabase.CreateWithOptions(FPath, WOpts);
    end, 'writable open blocked by another process');
    ExpectBusy(procedure begin
      TSuzuneDatabase.CreateWithOptions(FPath, RO);
    end, 'read-only open blocked by another process writer');
    // Release the helper and wait for it to exit cleanly.
    begin
      ReleaseCh := TFileChannel.Create(FReleasePath, caReadWrite,
        cdOpenOrCreate);
      ReleaseCh.Close();
    end;
    Code := Child.WaitForExit();
    AssertEquals('lock helper exited successfully', Int32(0), Int32(Code));
  finally
    if Child.Running() then
    begin
      Child.Kill();
      Child.WaitForExit();
    end;
    if FileExists(FMarkerPath) then
      DeleteFile(FMarkerPath);
    if FileExists(FReleasePath) then
      DeleteFile(FReleasePath);
    Child := nil;
  end;

  // The child released its lock on exit, so the environment can open again.
  Db := TSuzuneDatabase.CreateWithOptions(FPath, WriterOptions(1000));
  try
    AssertEquals('database opens after the holding process exits', Int32(0),
      Int32(ReadPageValue(Db, 1)));
  finally
    Db.Close();
  end;
end;

procedure TSuzuneEnvironmentTest.TestCheckpointRespectsTransactions();
var
  Db: TSuzuneDatabase;
  Conn: TSuzuneConnection;
  Tx: TSuzuneTransaction;
begin
  Db := TSuzuneDatabase.CreateWithOptions(FPath, WriterOptions(5000));
  try
    WritePageValue(Db, 1, 10);
    Conn := Db.OpenConnection();
    try
      Tx := Db.BeginRead();
      try
        AssertFalse('checkpoint false while a reader is active',
          Db.Checkpoint());
        AssertFalse('try checkpoint false while a reader is active',
          Db.TryCheckpoint());
        AssertFalse('connection checkpoint false while a reader is active',
          Conn.Checkpoint());
      finally
        Tx.Rollback();
      end;

      // A write transaction on the calling thread must not self-deadlock.
      Tx := Db.BeginWrite();
      try
        WritePageByte(Tx, 1, 11);
        AssertFalse('checkpoint false inside own write transaction',
          Db.Checkpoint());
      finally
        Tx.Rollback();
      end;

      // A writer on another connection also makes Checkpoint report False
      // immediately rather than waiting on the writer lock.
      Tx := Conn.BeginWrite();
      try
        AssertFalse('checkpoint false while another writer is active',
          Db.Checkpoint());
        AssertFalse('connection checkpoint false while writer is active',
          Conn.Checkpoint());
      finally
        Tx.Rollback();
      end;

      Tx := Conn.BeginWrite();
      try
        WritePageByte(Tx, 1, 12);
        Tx.Commit();
      finally
        Tx.Rollback();
      end;
      AssertTrue('checkpoint succeeds after transactions end',
        Db.Checkpoint());
      AssertEquals('WAL reset after checkpoint', Int32(0), Int32(Db.FrameCount));
    finally
      Conn.Close();
    end;
  finally
    Db.Close();
  end;
end;

procedure TSuzuneEnvironmentTest.TestConnectionCheckpointAndBackgroundOptions();
var
  Db: TSuzuneDatabase;
  Conn: TSuzuneConnection;
  Tx: TSuzuneTransaction;
begin
  Db := TSuzuneDatabase.CreateWithOptions(FPath, WriterOptions(5000));
  try
    Conn := Db.OpenConnection();
    try
      Tx := Conn.BeginWrite();
      try
        WritePageByte(Tx, 1, 7);
        AssertFalse('connection checkpoint refuses own write transaction',
          Conn.Checkpoint());
        Tx.Commit();
      finally
        Tx.Rollback();
      end;
      AssertTrue('connection checkpoint succeeds after commit',
        Conn.Checkpoint());
      AssertEquals('WAL empty after connection checkpoint', Int32(0),
        Int32(Db.FrameCount));
    finally
      Conn.Close();
    end;

    Db.StartBackgroundCheckpoint(50);
    AssertTrue('background checkpoint running',
      Db.BackgroundCheckpointRunning);
    AssertEquals('background interval reflected in Options', Int32(50),
      Int32(Db.Options.CheckpointIntervalMs));
    Db.StopBackgroundCheckpoint();
    AssertFalse('background checkpoint stopped',
      Db.BackgroundCheckpointRunning);
    AssertEquals('stopped interval reflected in Options', Int32(0),
      Int32(Db.Options.CheckpointIntervalMs));

    Db.CheckpointIntervalMs := 20;
    AssertTrue('interval property starts background checkpoint',
      Db.BackgroundCheckpointRunning);
    Db.CheckpointIntervalMs := 0;
    AssertFalse('interval property stops background checkpoint',
      Db.BackgroundCheckpointRunning);
  finally
    Db.Close();
  end;
end;

procedure TSuzuneEnvironmentTest.TestReadOnlyWALRecoveryDoesNotTruncate();
var
  Db: TSuzuneDatabase;
  Ch: TFileChannel;
  SizeBefore, SizeTruncated, SizeAfter: Int64;
  RO: TSuzuneDatabaseOptions;
begin
  Db := TSuzuneDatabase.Create(FPath);
  try
    WritePageValue(Db, 1, 11);   // committed transaction 1
    WritePageValue(Db, 1, 22);   // committed transaction 2
  finally
    Db.Close();
  end;

  Ch := TFileChannel.Create(FWalPath, caReadWrite, cdOpenExisting);
  try
    SizeBefore := Ch.Size();
    SizeTruncated := SizeBefore - 100;
    Ch.SetSize(SizeTruncated);
    Ch.Sync(False);
  finally
    Ch.Close();
  end;

  RO := ReadOnlyOptions();
  Db := TSuzuneDatabase.CreateWithOptions(FPath, RO);
  try
    AssertEquals('read-only recovery reads last valid commit', Int32(11),
      Int32(ReadPageValue(Db, 1)));
    AssertEquals('read-only recovery ignores torn frames', Int32(2),
      Int32(Db.FrameCount));
  finally
    Db.Close();
  end;

  Ch := TFileChannel.Create(FWalPath, caRead, cdOpenExisting);
  try
    SizeAfter := Ch.Size();
  finally
    Ch.Close();
  end;
  AssertEquals('read-only recovery did not modify the WAL file',
    SizeTruncated, SizeAfter);

  Db := TSuzuneDatabase.Create(FPath);
  try
    AssertEquals('writable recovery sees the last valid commit', Int32(11),
      Int32(ReadPageValue(Db, 1)));
  finally
    Db.Close();
  end;

  Ch := TFileChannel.Create(FWalPath, caRead, cdOpenExisting);
  try
    SizeAfter := Ch.Size();
  finally
    Ch.Close();
  end;
  AssertTrue('writable recovery truncated the torn tail',
    SizeAfter < SizeTruncated);
end;

procedure TSuzuneEnvironmentTest.TestInvalidDatabaseFiles();
var
  Ch: TFileChannel;
  Db: TSuzuneDatabase;
  Opts: TSuzuneDatabaseOptions;
begin
  // 100-byte short file: must be rejected, not reinitialised.
  Ch := TFileChannel.Create(FPath, caReadWrite, cdOpenOrCreate);
  try
    Ch.SetSize(100);
    Ch.Sync(False);
  finally
    Ch.Close();
  end;
  ExpectCorrupt(procedure begin TSuzuneDatabase.Create(FPath); end,
    'short database file is rejected');
  DeleteDatabaseFiles();

  // Non-page-multiple size: also corrupt.
  Ch := TFileChannel.Create(FPath, caReadWrite, cdOpenOrCreate);
  try
    Ch.SetSize(Int64(2) * SuzunePageSize + 1);
    Ch.Sync(False);
  finally
    Ch.Close();
  end;
  ExpectCorrupt(procedure begin TSuzuneDatabase.Create(FPath); end,
    'non-page-multiple database file is rejected');
  DeleteDatabaseFiles();

  // A header-only file (one page) is too short for a valid database.
  Ch := TFileChannel.Create(FPath, caReadWrite, cdOpenOrCreate);
  try
    Ch.SetSize(SuzunePageSize);
    Ch.Sync(False);
  finally
    Ch.Close();
  end;
  ExpectCorrupt(procedure begin TSuzuneDatabase.Create(FPath); end,
    'one-page database file is rejected');
  DeleteDatabaseFiles();

  // CreateIfMissing=False on a missing path reports a SuzuDB state error.
  Opts := WriterOptions(0);
  Opts.CreateIfMissing := False;
  ExpectStateError(procedure begin
    TSuzuneDatabase.CreateWithOptions(FPath + '.missing', Opts);
  end, 'missing database with CreateIfMissing=False fails');
  AssertFalse('missing database was not created',
    FileExists(FPath + '.missing'));

  // An existing zero-length file is treated as a new empty database.
  Ch := TFileChannel.Create(FPath, caReadWrite, cdOpenOrCreate);
  Ch.Close();
  Db := TSuzuneDatabase.Create(FPath);
  try
    WritePageValue(Db, 1, 5);
    AssertEquals('zero-length file initialised as new database', Int32(5),
      Int32(ReadPageValue(Db, 1)));
  finally
    Db.Close();
  end;
end;

procedure TSuzuneEnvironmentTest.TestOpenOfBusyPathDoesNotBlockOtherPaths();
var
  Db: TSuzuneDatabase;
  OtherPath, OtherWalPath: string;
  Raw: TFileChannel;
  Opener: TSuzuneOpenAttemptThread;
  StartNs, ElapsedMs: Int64;
begin
  OtherPath := FPath + '.other';
  OtherWalPath := OtherPath + '-wal';
  if FileExists(OtherPath) then DeleteFile(OtherPath);
  if FileExists(OtherWalPath) then DeleteFile(OtherWalPath);
  Db := TSuzuneDatabase.Create(FPath);
  Db.Close();

  Raw := TFileChannel.Create(FPath, caReadWrite, cdOpenExisting);
  try
    AssertTrue('raw exclusive lock acquired', Raw.TryLock(True));
    Opener := TSuzuneOpenAttemptThread.Create(FPath, WriterOptions(5000));
    try
      Opener.Start();
      AssertTrue('opener started', Opener.Started.WaitFor(2000) = wrSignaled);
      WaitMs(80);   // let the opener reach the file-lock wait
      StartNs := InstantNow().Nanoseconds;
      Db := TSuzuneDatabase.CreateWithOptions(OtherPath, WriterOptions(0));
      try
        ElapsedMs := (InstantNow().Nanoseconds - StartNs) div 1000000;
      finally
        Db.Close();
      end;
      AssertTrue('unrelated open was not blocked by the busy path (' +
        IntToStr(ElapsedMs) + ' ms)', ElapsedMs < 1500);
    finally
      Raw.Unlock();
      Raw.Close();
      Opener.WaitFor();
      AssertFalse('blocked opener failed: ' + Opener.ErrorMessage,
        Opener.Failed);
      AssertTrue('blocked opener eventually succeeded', Opener.Succeeded);
      Opener := nil;
    end;
  finally
    if FileExists(OtherPath) then DeleteFile(OtherPath);
    if FileExists(OtherWalPath) then DeleteFile(OtherWalPath);
  end;
end;

procedure TSuzuneEnvironmentTest.TestBusyTimeoutWaitsAndFails();
var
  Db: TSuzuneDatabase;
  ConnA, ConnB: TSuzuneConnection;
  TxA: TSuzuneTransaction;
  Opts: TSuzuneConnectionOptions;
  Attempt: TSuzuneWriteAttemptThread;
begin
  Db := TSuzuneDatabase.CreateWithOptions(FPath, WriterOptions(5000));
  try
    ConnA := Db.OpenConnection();
    // Zero timeout: fail immediately while ConnA holds the writer lock.
    Opts := DefaultConnectionOptions();
    Opts.BusyTimeoutMs := 0;
    ConnB := Db.OpenConnection(Opts);
    try
      TxA := ConnA.BeginWrite();
      try
        ExpectBusy(procedure begin ConnB.BeginWrite(); end,
          'zero busy timeout fails immediately');
      finally
        TxA.Rollback();
      end;
    finally
      ConnB.Close();
    end;

    // Positive timeout: fail with ESuzuneBusyError after waiting.
    Opts := DefaultConnectionOptions();
    Opts.BusyTimeoutMs := 40;
    ConnB := Db.OpenConnection(Opts);
    try
      TxA := ConnA.BeginWrite();
      try
        ExpectBusy(procedure begin ConnB.BeginWrite(); end,
          'positive busy timeout expires');
      finally
        TxA.Rollback();
      end;
    finally
      ConnB.Close();
    end;

    // A waiting writer acquires the lock once the holder releases it.
    Opts := DefaultConnectionOptions();
    Opts.BusyTimeoutMs := 2000;
    ConnB := Db.OpenConnection(Opts);
    try
      TxA := ConnA.BeginWrite();
      try
        Attempt := TSuzuneWriteAttemptThread.Create(ConnB);
        try
          Attempt.Start();
          WaitMs(40);
          AssertFalse('writer is still waiting', Attempt.Acquired);
          TxA.Rollback();
          Attempt.WaitFor();
          AssertTrue('waiting writer acquired the lock', Attempt.Acquired);
          AssertFalse('waiting writer did not fail', Attempt.Failed);
        finally
          Attempt := nil;
        end;
      finally
        TxA.Rollback();
      end;
    finally
      ConnB.Close();
    end;

    // Negative timeout waits indefinitely until the holder releases.
    Opts := DefaultConnectionOptions();
    Opts.BusyTimeoutMs := -1;
    ConnB := Db.OpenConnection(Opts);
    try
      TxA := ConnA.BeginWrite();
      try
        Attempt := TSuzuneWriteAttemptThread.Create(ConnB);
        try
          Attempt.Start();
          WaitMs(40);
          AssertFalse('negative-timeout writer is still waiting',
            Attempt.Acquired);
          TxA.Rollback();
          Attempt.WaitFor();
          AssertTrue('negative-timeout writer acquired after release',
            Attempt.Acquired);
          AssertFalse('negative-timeout writer did not fail', Attempt.Failed);
        finally
          Attempt := nil;
        end;
      finally
        TxA.Rollback();
      end;
    finally
      ConnB.Close();
    end;
  finally
    ConnA.Close();
    Db.Close();
  end;
end;

procedure TSuzuneEnvironmentTest.TestAutoCheckpoint();
var
  Opts: TSuzuneDatabaseOptions;
  Db: TSuzuneDatabase;
begin
  Opts := WriterOptions(5000);
  Opts.AutoCheckpointBytes := 1;
  Db := TSuzuneDatabase.CreateWithOptions(FPath, Opts);
  try
    WritePageValue(Db, 1, 61);
    AssertEquals('commit triggered automatic checkpoint', Int32(0),
      Int32(Db.FrameCount));
    AssertTrue('checkpoint counted', Db.CheckpointCount >= 1);
    AssertEquals('data readable after automatic checkpoint', Int32(61),
      Int32(ReadPageValue(Db, 1)));
  finally
    Db.Close();
  end;

  Db := TSuzuneDatabase.Create(FPath);
  try
    AssertEquals('data persisted after reopen', Int32(61),
      Int32(ReadPageValue(Db, 1)));
  finally
    Db.Close();
  end;
end;

procedure TSuzuneEnvironmentTest.TestWalLimitAndCheckpointBackpressure();
var
  Opts: TSuzuneDatabaseOptions;
  Db: TSuzuneDatabase;
  Reader: TSuzuneTransaction;
  Tx: TSuzuneTransaction;
begin
  Opts := WriterOptions(5000);
  Opts.WalSizeLimitBytes := 1000;
  Db := TSuzuneDatabase.CreateWithOptions(FPath, Opts);
  try
    Reader := Db.BeginRead();
    try
      WritePageValue(Db, 1, 5);
      AssertTrue('WAL grows past the limit while a reader pins a snapshot',
        Db.FrameCount > 0);
      AssertTrue('WAL bytes exceed the limit', Db.WalBytes > 1000);
      AssertEquals('reader snapshot still sees the old page', Int32(0),
        Int32(ReadPageByte(Reader, 1)));

      // With the reader still active, a checkpoint is impossible and the
      // writer is rejected with a busy error rather than growing the WAL
      // without bound.
      ExpectBusy(procedure begin Db.BeginWrite(); end,
        'WAL limit blocks a new writer while a reader is active');
    finally
      Reader.Rollback();
    end;

    // Once the reader releases its snapshot, the next write checkpoints the
    // WAL first and then succeeds.
    Tx := Db.BeginWrite();
    try
      WritePageByte(Tx, 1, 6);
      Tx.Commit();
    finally
      Tx.Rollback();
    end;
    AssertEquals('WAL trimmed after checkpoint', Int32(0),
      Int32(Db.FrameCount));
    AssertTrue('checkpoint performed', Db.CheckpointCount >= 2);
    AssertEquals('latest data visible', Int32(6),
      Int32(ReadPageValue(Db, 1)));
  finally
    Db.Close();
  end;
end;

procedure TSuzuneEnvironmentTest.TestBackgroundCheckpoint();
var
  Opts: TSuzuneDatabaseOptions;
  Db: TSuzuneDatabase;
  Reader: TSuzuneTransaction;
  Waited: Int;
begin
  Opts := WriterOptions(5000);
  Opts.CheckpointIntervalMs := 10;
  Db := TSuzuneDatabase.CreateWithOptions(FPath, Opts);
  try
    AssertTrue('background checkpointer running',
      Db.BackgroundCheckpointRunning);
    Reader := Db.BeginRead();
    try
      WritePageValue(Db, 1, 33);
      AssertTrue('commit left WAL frames', Db.FrameCount > 0);
      // A failed close must leave the background checkpointer running.
      ExpectStateError(procedure begin Db.Close(); end,
        'close with an active reader is refused');
      AssertTrue('background checkpointer still running after failed close',
        Db.BackgroundCheckpointRunning);
      WaitMs(80);
      AssertTrue('background checkpoint cannot pass an active reader',
        Db.FrameCount > 0);
    finally
      Reader.Rollback();
    end;

    Waited := 0;
    while (Db.FrameCount > 0) and (Waited < 200) do
    begin
      WaitMs(10);
      Inc(Waited);
    end;
    AssertEquals('background checkpoint ran after reader closed', Int32(0),
      Int32(Db.FrameCount));
    AssertTrue('background checkpoint counted', Db.CheckpointCount >= 1);
    AssertEquals('background-checkpointed data readable', Int32(33),
      Int32(ReadPageValue(Db, 1)));

    Db.StopBackgroundCheckpoint();
    AssertFalse('background checkpointer stopped',
      Db.BackgroundCheckpointRunning);
    WritePageValue(Db, 1, 34);
    AssertTrue('no automatic checkpoint with thresholds unset',
      Db.FrameCount > 0);
  finally
    Db.Close();
  end;
end;

procedure TSuzuneEnvironmentTest.TestDatabaseCloseWithWriteTransaction();
var
  Db: TSuzuneDatabase;
  Tx: TSuzuneTransaction;
begin
  Db := TSuzuneDatabase.Create(FPath);
  try
    Tx := Db.BeginWrite();
    try
      WritePageByte(Tx, 1, 9);
      ExpectStateError(procedure begin Db.Close(); end,
        'database with an active write transaction refuses to close');
    finally
      Tx.Rollback();
    end;
    // The failed close left the environment usable.
    WritePageValue(Db, 1, 10);
    AssertEquals('database usable after refused close', Int32(10),
      Int32(ReadPageValue(Db, 1)));
  finally
    Db.Close();
  end;
end;

procedure TSuzuneEnvironmentTest.TestWalLimitAllowsEmptyWal();
var
  Opts: TSuzuneDatabaseOptions;
  Db: TSuzuneDatabase;
begin
  // A limit smaller than the 48-byte WAL header must not block writes while
  // the WAL has no committed frames.
  Opts := WriterOptions(5000);
  Opts.WalSizeLimitBytes := 1;
  Db := TSuzuneDatabase.CreateWithOptions(FPath, Opts);
  try
    WritePageValue(Db, 1, 21);
    // Commit auto-checkpoints because the 1-byte limit is exceeded.
    AssertEquals('post-commit checkpoint cleared WAL', Int32(0),
      Int32(Db.FrameCount));
    WritePageValue(Db, 1, 22);
    AssertEquals('second write allowed too', Int32(22),
      Int32(ReadPageValue(Db, 1)));
  finally
    Db.Close();
  end;
end;

procedure TSuzuneEnvironmentTest.TestManyReadersAndContendingWriters();
var
  Opts: TSuzuneDatabaseOptions;
  Db: TSuzuneDatabase;
  Readers: array[0..3] of TSuzuneStressReaderThread;
  Writers: array[0..1] of TSuzuneStressWriterThread;
  RConns: array[0..3] of TSuzuneConnection;
  WConns: array[0..1] of TSuzuneConnection;
  I, Waited: Int;
  Tx: TSuzuneTransaction;
  Cat: TSuzuneCatalog;
  Def: TTableDef;
  Col: TSuzuneCollection;
  FinalCount: Int;
  Gate: TEvent;
  WOpts: TSuzuneConnectionOptions;
begin
  Opts := WriterOptions(15000);
  Opts.AutoCheckpointBytes := 4096;
  Opts.WalSizeLimitBytes := 2000000;
  Opts.CheckpointIntervalMs := 10;
  WOpts := DefaultConnectionOptions();
  WOpts.BusyTimeoutMs := 15000;
  for I := 0 to 3 do
    RConns[I] := nil;
  for I := 0 to 1 do
    WConns[I] := nil;
  Db := TSuzuneDatabase.CreateWithOptions(FPath, Opts);
  try
    CreateStressCollection(Db);
    try
      Gate := TEvent.Create(True, False);
      for I := 0 to 3 do
      begin
        RConns[I] := Db.OpenConnection();
        Readers[I] := TSuzuneStressReaderThread.Create(RConns[I], 25, Gate);
      end;
      for I := 0 to 1 do
      begin
        WConns[I] := Db.OpenConnection(WOpts);
        Writers[I] := TSuzuneStressWriterThread.Create(WConns[I],
          'w' + IntToStr(I) + '_', 15, Gate);
      end;

      for I := 0 to 3 do
        Readers[I].Start();
      for I := 0 to 1 do
        Writers[I].Start();
      Gate.SetEvent();
      for I := 0 to 3 do
        Readers[I].WaitFor();
      for I := 0 to 1 do
        Writers[I].WaitFor();

      for I := 0 to 3 do
      begin
        AssertFalse('reader ' + IntToStr(I) + ' failed: ' +
          Readers[I].ErrorMessage, Readers[I].Failed);
        AssertTrue('reader ' + IntToStr(I) + ' ran checks',
          Readers[I].Checks > 0);
        AssertTrue('reader ' + IntToStr(I) + ' saw only committed counts',
          (Readers[I].MinSeen >= 5) and (Readers[I].MaxSeen <= 35));
        Readers[I] := nil;
      end;
      for I := 0 to 1 do
      begin
        AssertFalse('writer ' + IntToStr(I) + ' failed: ' +
          Writers[I].ErrorMessage, Writers[I].Failed);
        AssertEquals('writer ' + IntToStr(I) + ' inserted all documents',
          Int32(15), Int32(Writers[I].Inserted));
        Writers[I] := nil;
      end;

      for I := 0 to 3 do
        RConns[I].Close();
      for I := 0 to 1 do
        WConns[I].Close();

      Tx := Db.BeginRead();
      try
        Cat := TSuzuneCatalog.Create(Tx);
        AssertTrue('stress collection still present',
          Cat.FindCollection('stress', Def));
        Col := TSuzuneCollection.Create(Tx, Cat, Def);
        FinalCount := Col.Count('{}');
        AssertEquals('all initial and concurrent writer documents present',
          Int32(35), Int32(FinalCount));
      finally
        Tx.Rollback();
      end;

      // With the background checkpointer running and a 4 KiB auto-checkpoint
      // threshold, the WAL left by the final commits should drain promptly.
      Waited := 0;
      while (Db.FrameCount > 0) and (Waited < 300) do
      begin
        WaitMs(10);
        Inc(Waited);
      end;
      AssertTrue('checkpointing occurred during the stress run',
        Db.CheckpointCount >= 1);
      AssertEquals('WAL drained after the stress run', Int32(0),
        Int32(Db.FrameCount));
      AssertTrue('WAL stayed below the configured limit',
        Db.WalBytes < 2000000);
    except
      for I := 0 to 3 do
        if RConns[I] <> nil then
          RConns[I].Close();
      for I := 0 to 1 do
        if WConns[I] <> nil then
          WConns[I].Close();
      raise;
    end;
  finally
    Db.Close();
  end;
end;

initialization
  RegisterTest(TSuzuneEnvironmentTest);

end.
