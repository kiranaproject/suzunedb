unit Suzune.Table;

// Suzune.Table
// ============
// A simple row table built from the SuzuDB catalog, B+tree and record codec.
//
// Every table has an implicit Int64 rowid. The B+tree key is the rowid
// encoded as 8 big-endian bytes (with the sign bit flipped), so in-order
// B+tree traversal is numeric rowid order. Row values are encoded with
// Suzune.Record.
//
// The reserved empty key (length 0) stores the next rowid, encoded with the
// same 8-byte key codec; real row keys are always 8 bytes, so there is no
// collision.

interface

uses
  SysUtils, Suzune.Errors, Suzune.Types, Suzune.Database, Suzune.BTree,
  Suzune.Record, Suzune.Catalog, Suzune.Keys;

type
  TSuzuneTable = class
  private
    FTx: TSuzuneTransaction;
    FCatalog: TSuzuneCatalog;
    FDef: TTableDef;
    FTree: TSuzuneBTree;

    procedure SyncRoot();
    function NextRowId(): Int64;
    procedure SetNextRowId(AValue: Int64);
  public
    constructor Create(ATx: TSuzuneTransaction;
      ACatalog: TSuzuneCatalog; const ADef: TTableDef);
    function Definition(): TTableDef;
    function Insert(const AValues: TValueArray): Int64;
    function Get(ARowId: Int64; var AValues: TValueArray): Boolean;
    function Update(ARowId: Int64; const AValues: TValueArray): Boolean;
    function Delete(ARowId: Int64): Boolean;
    function FirstRow(out ARowId: Int64; var AValues: TValueArray): Boolean;
    function NextRow(out ARowId: Int64; var AValues: TValueArray): Boolean;
  end;

implementation

constructor TSuzuneTable.Create(ATx: TSuzuneTransaction;
  ACatalog: TSuzuneCatalog; const ADef: TTableDef);
begin
  inherited Create();
  FTx := ATx;
  FCatalog := ACatalog;
  FDef := ADef;
  FTree := TSuzuneBTree.Create(FTx, ADef.RootPage);
end;

function TSuzuneTable.Definition(): TTableDef;
begin
  Result := FDef;
end;

procedure TSuzuneTable.SyncRoot();
begin
  if FTree.RootPage() <> FDef.RootPage then
  begin
    FDef.RootPage := FTree.RootPage();
    if FCatalog <> nil then
      FCatalog.UpdateTable(FDef);
  end;
end;

function TSuzuneTable.NextRowId(): Int64;
var
  Raw: string;
begin
  if FTree.Get('', Raw) then
    Result := DecodeSortableInt64(Raw)
  else
    Result := 1;
end;

procedure TSuzuneTable.SetNextRowId(AValue: Int64);
begin
  FTree.Put('', EncodeSortableInt64(AValue));
end;

function TSuzuneTable.Insert(const AValues: TValueArray): Int64;
var
  RowId: Int64;
  Key, Raw: string;
begin
  RowId := NextRowId();
  SetNextRowId(RowId + 1);
  Key := EncodeSortableInt64(RowId);
  Raw := EncodeValues(AValues);
  FTree.Put(Key, Raw);
  SyncRoot();
  Result := RowId;
end;

function TSuzuneTable.Get(ARowId: Int64; var AValues: TValueArray): Boolean;
var
  Raw: string;
begin
  Result := FTree.Get(EncodeSortableInt64(ARowId), Raw);
  if Result then
    DecodeValues(Raw, AValues);
end;

function TSuzuneTable.Update(ARowId: Int64;
  const AValues: TValueArray): Boolean;
var
  Key, Raw: string;
begin
  Key := EncodeSortableInt64(ARowId);
  if not FTree.Exists(Key) then
  begin
    Result := False;
    Exit;
  end;
  Raw := EncodeValues(AValues);
  FTree.Put(Key, Raw);
  SyncRoot();
  Result := True;
end;

function TSuzuneTable.Delete(ARowId: Int64): Boolean;
begin
  Result := FTree.Delete(EncodeSortableInt64(ARowId));
  if Result then
    SyncRoot();
end;

function TSuzuneTable.FirstRow(out ARowId: Int64;
  var AValues: TValueArray): Boolean;
var
  Key, Raw: string;
  Found: Boolean;
begin
  Found := FTree.First(Key, Raw);
  while Found and (Length(Key) = 0) do
    Found := FTree.Next(Key, Raw);
  if not Found then
  begin
    Result := False;
    Exit;
  end;
  ARowId := DecodeSortableInt64(Key);
  DecodeValues(Raw, AValues);
  Result := True;
end;

function TSuzuneTable.NextRow(out ARowId: Int64;
  var AValues: TValueArray): Boolean;
var
  Key, Raw: string;
  Found: Boolean;
begin
  Found := FTree.Next(Key, Raw);
  while Found and (Length(Key) = 0) do
    Found := FTree.Next(Key, Raw);
  if not Found then
  begin
    Result := False;
    Exit;
  end;
  ARowId := DecodeSortableInt64(Key);
  DecodeValues(Raw, AValues);
  Result := True;
end;

end.
