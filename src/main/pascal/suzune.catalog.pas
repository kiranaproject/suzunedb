unit Suzune.Catalog;

// Suzune.Catalog
// ==============
// The SuzuDB schema catalog.
//
// Page 1 of every database is the catalog page. Its payload holds two UInt32
// root page numbers: the schema catalog B+tree at offset 0 and the secondary
// index catalog B+tree at offset 4 (0 while the respective tree is empty).
//
// The schema catalog B+tree maps schema names to encoded table/collection
// definitions:
//
//   name (text), root page (int), column count (int), kind (int),
//   then for each column: name (text), value kind (int), primary-key (int).
//
// The index catalog B+tree maps (collection name, index name) to encoded
// index definitions:
//
//   index name (text), collection (text), field count (int), unique (int),
//   root page (int), then each indexed field path (text), then sparse (int),
//   then the numeric key encoding version (int), then the partial-index
//   filter (text; empty for a full index), then the shadow root page (int),
//   the last scanned document key (text), the rebuild session id (int) and
//   the per-attempt rebuild token (int). Definitions written before those
//   trailing values were added decode missing flags as non-sparse, missing
//   encodings as the legacy Float64 numeric encoding, missing filters/rebuild
//   state as a full index with no rebuild in progress, and missing rebuild
//   tokens as zero.
//
// Table, collection and index trees are ordinary B+tree roots. When a tree's
// root page changes (a root split), its definition must be written back.

interface

uses
  SysUtils, Suzune.Errors, Suzune.Types, Suzune.Page, Suzune.Database,
  Suzune.BTree, Suzune.Record;

type
  TSchemaKind = (skTable, skCollection);

  TColumnDef = record
    Name: string;
    Kind: TValueKind;
    PrimaryKey: Boolean;
  end;

  TColumnDefArray = array of TColumnDef;
  TStringArray = array of string;

  TTableDef = record
    Name: string;
    RootPage: TPageNo;
    Kind: TSchemaKind;
    Columns: TColumnDefArray;
  end;

  TIndexDef = record
    Name: string;
    Collection: string;
    Fields: TStringArray;
    Unique: Boolean;
    Sparse: Boolean;
    RootPage: TPageNo;
    EncodingVersion: Int;
    Filter: string;
    RebuildRootPage: TPageNo;
    RebuildLastKey: string;
    RebuildSessionId: Int64;
    RebuildToken: Int64;
  end;

  TIndexDefArray = array of TIndexDef;

  TSuzuneCatalog = class
  private
    FTx: TSuzuneTransaction;
    FRoot: TPageNo;
    FTree: TSuzuneBTree;
    FIndexRoot: TPageNo;
    FIndexTree: TSuzuneBTree;

    procedure LoadRoot();
    procedure StoreRoot(ARoot: TPageNo);
    function EnsureTree(): TSuzuneBTree;
    procedure SyncTreeRoot();
    procedure StoreIndexRoot(ARoot: TPageNo);
    function EnsureIndexTree(): TSuzuneBTree;
    procedure SyncIndexTreeRoot();
  public
    constructor Create(ATx: TSuzuneTransaction);
    function FindEntry(const AName: string; var ADef: TTableDef): Boolean;
    function FindTable(const AName: string; var ADef: TTableDef): Boolean;
    function FindCollection(const AName: string; var ADef: TTableDef): Boolean;
    function CreateTable(const AName: string;
      const AColumns: TColumnDefArray): TTableDef;
    function CreateCollection(const AName: string): TTableDef;
    function OpenTable(const AName: string): TSuzuneBTree;
    procedure UpdateTable(const ADef: TTableDef);

    function FindIndex(const ACollection, AName: string;
      var ADef: TIndexDef): Boolean;
    function RegisterIndexDef(const ACollection, AName: string;
      const AFields: array of string; AUnique: Boolean;
      ASparse: Boolean; ARootPage: TPageNo;
      AEncodingVersion: Int = IndexEncodingCurrent;
      const AFilter: string = ''): TIndexDef;
    function DeleteIndexDef(const ACollection, AName: string): Boolean;
    procedure UpdateIndexDef(const ADef: TIndexDef);
    procedure GetIndexes(const ACollection: string;
      var ADefs: TIndexDefArray);
  end;

implementation

const
  CatalogPageNo = 1;

function EncodeTableDef(const ADef: TTableDef): string;
var
  Values: TValueArray;
  I, N: Int;
begin
  N := 4 + Length(ADef.Columns) * 3;
  SetLength(Values, N);
  Values[0] := TextValue(ADef.Name);
  Values[1] := IntValue(Int64(ADef.RootPage));
  Values[2] := IntValue(Length(ADef.Columns));
  Values[3] := IntValue(Ord(ADef.Kind));
  for I := 0 to High(ADef.Columns) do
  begin
    Values[4 + I * 3] := TextValue(ADef.Columns[I].Name);
    Values[5 + I * 3] := IntValue(Ord(ADef.Columns[I].Kind));
    Values[6 + I * 3] := IntValue(Ord(ADef.Columns[I].PrimaryKey));
  end;
  Result := EncodeValues(Values);
end;

function DecodeTableDef(const AData: string): TTableDef;
var
  Values: TValueArray;
  I, N: Int;
begin
  DecodeValues(AData, Values);
  if Length(Values) < 4 then
    raise ESuzuneCorruptError.Create('Schema definition is too short');
  if (Values[0].Kind <> vkText) or (Values[1].Kind <> vkInt) or
     (Values[2].Kind <> vkInt) or (Values[3].Kind <> vkInt) then
    raise ESuzuneCorruptError.Create('Schema definition has invalid fields');

  Result.Name := Values[0].Data;
  Result.RootPage := TPageNo(Values[1].IntVal);
  N := Int(Values[2].IntVal);
  if N < 0 then
    raise ESuzuneCorruptError.Create('Schema definition has a bad column count');
  if Length(Values) <> 4 + N * 3 then
    raise ESuzuneCorruptError.Create('Schema definition has a bad column count');
  if Values[3].IntVal = Ord(skTable) then
    Result.Kind := skTable
  else if Values[3].IntVal = Ord(skCollection) then
    Result.Kind := skCollection
  else
    raise ESuzuneCorruptError.Create('Schema definition has an unknown kind');

  SetLength(Result.Columns, N);
  for I := 0 to N - 1 do
  begin
    Result.Columns[I].Name := Values[4 + I * 3].Data;
    Result.Columns[I].Kind := TValueKind(Int32(Values[5 + I * 3].IntVal));
    Result.Columns[I].PrimaryKey := Values[6 + I * 3].IntVal <> 0;
  end;
end;

function EncodeIndexDef(const ADef: TIndexDef): string;
var
  Values: TValueArray;
  I, N: Int;
begin
  if (ADef.EncodingVersion <> IndexEncodingLegacy) and
     (ADef.EncodingVersion <> IndexEncodingExact) then
    raise ESuzuneError.Create('Unsupported index encoding version');
  if (ADef.RebuildSessionId = 0) and
     ((ADef.RebuildRootPage <> 0) or (ADef.RebuildLastKey <> '') or
      (ADef.RebuildToken <> 0)) then
    raise ESuzuneError.Create('Index rebuild state is missing its session id');
  if (ADef.RebuildSessionId <> 0) and (ADef.RebuildRootPage = 0) then
    raise ESuzuneError.Create('Index rebuild state is missing its shadow root');
  N := 12 + Length(ADef.Fields);
  SetLength(Values, N);
  Values[0] := TextValue(ADef.Name);
  Values[1] := TextValue(ADef.Collection);
  Values[2] := IntValue(Length(ADef.Fields));
  Values[3] := IntValue(Ord(ADef.Unique));
  Values[4] := IntValue(Int64(ADef.RootPage));
  for I := 0 to High(ADef.Fields) do
    Values[5 + I] := TextValue(ADef.Fields[I]);
  Values[5 + Length(ADef.Fields)] := IntValue(Ord(ADef.Sparse));
  Values[6 + Length(ADef.Fields)] := IntValue(ADef.EncodingVersion);
  Values[7 + Length(ADef.Fields)] := TextValue(ADef.Filter);
  Values[8 + Length(ADef.Fields)] := IntValue(Int64(ADef.RebuildRootPage));
  Values[9 + Length(ADef.Fields)] := TextValue(ADef.RebuildLastKey);
  Values[10 + Length(ADef.Fields)] := IntValue(ADef.RebuildSessionId);
  Values[11 + Length(ADef.Fields)] := IntValue(ADef.RebuildToken);
  Result := EncodeValues(Values);
end;

function DecodeIndexDef(const AData: string): TIndexDef;
var
  Values: TValueArray;
  I, N: Int;
begin
  DecodeValues(AData, Values);

  // Legacy single-field definition: name, collection, field path, root page.
  if Length(Values) = 4 then
  begin
    if (Values[0].Kind <> vkText) or (Values[1].Kind <> vkText) or
       (Values[2].Kind <> vkText) or (Values[3].Kind <> vkInt) then
      raise ESuzuneCorruptError.Create('Index definition has invalid fields');
    Result.Name := Values[0].Data;
    Result.Collection := Values[1].Data;
    SetLength(Result.Fields, 1);
    Result.Fields[0] := Values[2].Data;
    Result.Unique := False;
    Result.Sparse := False;
    Result.RootPage := TPageNo(Values[3].IntVal);
    Result.EncodingVersion := IndexEncodingLegacy;
    Result.Filter := '';
    Result.RebuildRootPage := 0;
    Result.RebuildLastKey := '';
    Result.RebuildSessionId := 0;
    Result.RebuildToken := 0;
    Exit;
  end;

  if Length(Values) < 5 then
    raise ESuzuneCorruptError.Create('Index definition has the wrong size');
  if (Values[0].Kind <> vkText) or (Values[1].Kind <> vkText) or
     (Values[2].Kind <> vkInt) or (Values[3].Kind <> vkInt) or
     (Values[4].Kind <> vkInt) then
    raise ESuzuneCorruptError.Create('Index definition has invalid fields');
  Result.Name := Values[0].Data;
  Result.Collection := Values[1].Data;
  N := Int(Values[2].IntVal);
  if N < 1 then
    raise ESuzuneCorruptError.Create('Index definition has no fields');
  if (Length(Values) <> 5 + N) and (Length(Values) <> 6 + N) and
     (Length(Values) <> 7 + N) and (Length(Values) <> 8 + N) and
     (Length(Values) <> 11 + N) and (Length(Values) <> 12 + N) then
    raise ESuzuneCorruptError.Create('Index definition has a bad field count');
  if (Values[3].IntVal <> 0) and (Values[3].IntVal <> 1) then
    raise ESuzuneCorruptError.Create('Index definition has a bad unique flag');
  Result.Unique := Values[3].IntVal <> 0;
  Result.Sparse := False;
  Result.Filter := '';
  Result.RebuildRootPage := 0;
  Result.RebuildLastKey := '';
  Result.RebuildSessionId := 0;
  Result.RebuildToken := 0;
  if Length(Values) >= 6 + N then
  begin
    if (Values[5 + N].Kind <> vkInt) or
       ((Values[5 + N].IntVal <> 0) and (Values[5 + N].IntVal <> 1)) then
      raise ESuzuneCorruptError.Create('Index definition has a bad sparse flag');
    Result.Sparse := Values[5 + N].IntVal <> 0;
  end;
  Result.EncodingVersion := IndexEncodingLegacy;
  if Length(Values) >= 7 + N then
  begin
    if (Values[6 + N].Kind <> vkInt) or
       ((Values[6 + N].IntVal <> IndexEncodingLegacy) and
        (Values[6 + N].IntVal <> IndexEncodingExact)) then
      raise ESuzuneCorruptError.Create(
        'Index definition has a bad encoding version');
    Result.EncodingVersion := Int(Values[6 + N].IntVal);
  end;
  if Length(Values) >= 8 + N then
  begin
    if Values[7 + N].Kind <> vkText then
      raise ESuzuneCorruptError.Create('Index filter is not text');
    Result.Filter := Values[7 + N].Data;
  end;
  if (Length(Values) = 11 + N) or (Length(Values) = 12 + N) then
  begin
    if (Values[8 + N].Kind <> vkInt) or (Values[9 + N].Kind <> vkText) or
       (Values[10 + N].Kind <> vkInt) then
      raise ESuzuneCorruptError.Create('Index rebuild state has invalid fields');
    Result.RebuildRootPage := TPageNo(Values[8 + N].IntVal);
    Result.RebuildLastKey := Values[9 + N].Data;
    Result.RebuildSessionId := Values[10 + N].IntVal;
    if (Result.RebuildSessionId = 0) and
       ((Result.RebuildRootPage <> 0) or (Result.RebuildLastKey <> '')) then
      raise ESuzuneCorruptError.Create(
        'Index rebuild state is missing its session id');
    if (Result.RebuildSessionId <> 0) and
       (Result.RebuildRootPage = 0) then
      raise ESuzuneCorruptError.Create(
        'Index rebuild state is missing its shadow root');
    if Length(Values) = 12 + N then
    begin
      if Values[11 + N].Kind <> vkInt then
        raise ESuzuneCorruptError.Create(
          'Index rebuild token is not an integer');
      Result.RebuildToken := Values[11 + N].IntVal;
      if (Result.RebuildSessionId = 0) and (Result.RebuildToken <> 0) then
        raise ESuzuneCorruptError.Create(
          'Index rebuild token is missing its session id');
    end;
  end;
  Result.RootPage := TPageNo(Values[4].IntVal);
  SetLength(Result.Fields, N);
  for I := 0 to N - 1 do
  begin
    if Values[5 + I].Kind <> vkText then
      raise ESuzuneCorruptError.Create('Index field path is not text');
    Result.Fields[I] := Values[5 + I].Data;
  end;
end;

function IndexDefKey(const ACollection, AName: string): string;
var
  Values: TValueArray;
begin
  SetLength(Values, 2);
  Values[0] := TextValue(ACollection);
  Values[1] := TextValue(AName);
  Result := EncodeValues(Values);
end;

constructor TSuzuneCatalog.Create(ATx: TSuzuneTransaction);
begin
  inherited Create();
  FTx := ATx;
  FTree := nil;
  FIndexTree := nil;
  LoadRoot();
end;

procedure TSuzuneCatalog.LoadRoot();
var
  P: TPageBuffer;
  Payload: TPagePayload;
  Kind: TPageKind;
begin
  Kind := FTx.ReadPage(CatalogPageNo, P);
  if Kind <> pkData then
    raise ESuzuneCorruptError.Create('Catalog page is not a data page');
  ExtractPayload(P, Payload);
  FRoot := ReadUInt32LE(Payload, 0);
  FIndexRoot := ReadUInt32LE(Payload, 4);
end;

procedure TSuzuneCatalog.StoreRoot(ARoot: TPageNo);
var
  P: TPageBuffer;
  Payload: TPagePayload;
  Kind: TPageKind;
begin
  Kind := FTx.ReadPage(CatalogPageNo, P);
  if Kind <> pkData then
    raise ESuzuneCorruptError.Create('Catalog page is not a data page');
  ExtractPayload(P, Payload);
  WriteUInt32LE(Payload, 0, ARoot);
  MakeDataPage(P, CatalogPageNo, Payload);
  FTx.WritePage(CatalogPageNo, P);
end;

function TSuzuneCatalog.EnsureTree(): TSuzuneBTree;
begin
  if FTree <> nil then
  begin
    Result := FTree;
    Exit;
  end;

  if FRoot = 0 then
  begin
    FTree := TSuzuneBTree.Create(FTx, 0);
    FRoot := FTree.RootPage();
    StoreRoot(FRoot);
  end
  else
    FTree := TSuzuneBTree.Create(FTx, FRoot);

  Result := FTree;
end;

procedure TSuzuneCatalog.SyncTreeRoot();
begin
  if FTree = nil then Exit;
  if FTree.RootPage() <> FRoot then
  begin
    FRoot := FTree.RootPage();
    StoreRoot(FRoot);
  end;
end;

procedure TSuzuneCatalog.StoreIndexRoot(ARoot: TPageNo);
var
  P: TPageBuffer;
  Payload: TPagePayload;
  Kind: TPageKind;
begin
  Kind := FTx.ReadPage(CatalogPageNo, P);
  if Kind <> pkData then
    raise ESuzuneCorruptError.Create('Catalog page is not a data page');
  ExtractPayload(P, Payload);
  WriteUInt32LE(Payload, 4, ARoot);
  MakeDataPage(P, CatalogPageNo, Payload);
  FTx.WritePage(CatalogPageNo, P);
end;

function TSuzuneCatalog.EnsureIndexTree(): TSuzuneBTree;
begin
  if FIndexTree <> nil then
  begin
    Result := FIndexTree;
    Exit;
  end;

  if FIndexRoot = 0 then
  begin
    FIndexTree := TSuzuneBTree.Create(FTx, 0);
    FIndexRoot := FIndexTree.RootPage();
    StoreIndexRoot(FIndexRoot);
  end
  else
    FIndexTree := TSuzuneBTree.Create(FTx, FIndexRoot);

  Result := FIndexTree;
end;

procedure TSuzuneCatalog.SyncIndexTreeRoot();
begin
  if FIndexTree = nil then Exit;
  if FIndexTree.RootPage() <> FIndexRoot then
  begin
    FIndexRoot := FIndexTree.RootPage();
    StoreIndexRoot(FIndexRoot);
  end;
end;

function TSuzuneCatalog.FindEntry(const AName: string;
  var ADef: TTableDef): Boolean;
var
  Tree: TSuzuneBTree;
  Raw: string;
begin
  if FRoot = 0 then
  begin
    Result := False;
    Exit;
  end;

  Tree := EnsureTree();
  Result := Tree.Get(AName, Raw);
  if Result then
    ADef := DecodeTableDef(Raw);
end;

function TSuzuneCatalog.FindTable(const AName: string;
  var ADef: TTableDef): Boolean;
begin
  Result := FindEntry(AName, ADef);
  if Result and (ADef.Kind <> skTable) then
    Result := False;
end;

function TSuzuneCatalog.FindCollection(const AName: string;
  var ADef: TTableDef): Boolean;
begin
  Result := FindEntry(AName, ADef);
  if Result and (ADef.Kind <> skCollection) then
    Result := False;
end;

function TSuzuneCatalog.CreateTable(const AName: string;
  const AColumns: TColumnDefArray): TTableDef;
var
  Existing: TTableDef;
  TableRoot: TPageNo;
  TableTree: TSuzuneBTree;
  I: Int;
begin
  if Length(AName) = 0 then
    raise ESuzuneError.Create('Table name must not be empty');
  if FindEntry(AName, Existing) then
    raise ESuzuneError.Create('Schema name already exists: ' + AName);

  TableTree := TSuzuneBTree.Create(FTx, 0);
  TableRoot := TableTree.RootPage();

  Result.Name := AName;
  Result.RootPage := TableRoot;
  Result.Kind := skTable;
  SetLength(Result.Columns, Length(AColumns));
  for I := 0 to High(AColumns) do
    Result.Columns[I] := AColumns[I];

  EnsureTree().Put(AName, EncodeTableDef(Result));
  SyncTreeRoot();
end;

function TSuzuneCatalog.CreateCollection(const AName: string): TTableDef;
var
  Existing: TTableDef;
  CollectionRoot: TPageNo;
  CollectionTree: TSuzuneBTree;
begin
  if Length(AName) = 0 then
    raise ESuzuneError.Create('Collection name must not be empty');
  if FindEntry(AName, Existing) then
    raise ESuzuneError.Create('Schema name already exists: ' + AName);

  CollectionTree := TSuzuneBTree.Create(FTx, 0);
  CollectionRoot := CollectionTree.RootPage();

  Result.Name := AName;
  Result.RootPage := CollectionRoot;
  Result.Kind := skCollection;
  SetLength(Result.Columns, 0);

  EnsureTree().Put(AName, EncodeTableDef(Result));
  SyncTreeRoot();
end;

function TSuzuneCatalog.OpenTable(const AName: string): TSuzuneBTree;
var
  Def: TTableDef;
begin
  if not FindTable(AName, Def) then
    raise ESuzuneError.Create('Table not found: ' + AName);
  Result := TSuzuneBTree.Create(FTx, Def.RootPage);
end;

procedure TSuzuneCatalog.UpdateTable(const ADef: TTableDef);
begin
  EnsureTree().Put(ADef.Name, EncodeTableDef(ADef));
  SyncTreeRoot();
end;

function TSuzuneCatalog.FindIndex(const ACollection, AName: string;
  var ADef: TIndexDef): Boolean;
var
  Tree: TSuzuneBTree;
  Raw: string;
begin
  if FIndexRoot = 0 then
  begin
    Result := False;
    Exit;
  end;

  Tree := EnsureIndexTree();
  Result := Tree.Get(IndexDefKey(ACollection, AName), Raw);
  if Result then
    ADef := DecodeIndexDef(Raw);
end;

function TSuzuneCatalog.RegisterIndexDef(const ACollection, AName: string;
  const AFields: array of string; AUnique: Boolean;
  ASparse: Boolean; ARootPage: TPageNo;
  AEncodingVersion: Int = IndexEncodingCurrent;
  const AFilter: string = ''): TIndexDef;
var
  Existing: TIndexDef;
  I: Int;
begin
  if Length(ACollection) = 0 then
    raise ESuzuneError.Create('Index collection name must not be empty');
  if Length(AName) = 0 then
    raise ESuzuneError.Create('Index name must not be empty');
  if Length(AFields) = 0 then
    raise ESuzuneError.Create('Index must have at least one field');
  for I := 0 to High(AFields) do
    if Length(AFields[I]) = 0 then
      raise ESuzuneError.Create('Index field path must not be empty');
  if FindIndex(ACollection, AName, Existing) then
    raise ESuzuneError.Create('Index already exists: ' + AName);

  Result.Name := AName;
  Result.Collection := ACollection;
  Result.Unique := AUnique;
  Result.Sparse := ASparse;
  Result.RootPage := ARootPage;
  Result.Filter := AFilter;
  Result.RebuildRootPage := 0;
  Result.RebuildLastKey := '';
  Result.RebuildSessionId := 0;
  Result.RebuildToken := 0;
  if (AEncodingVersion <> IndexEncodingLegacy) and
     (AEncodingVersion <> IndexEncodingExact) then
    raise ESuzuneError.Create('Unsupported index encoding version');
  Result.EncodingVersion := AEncodingVersion;
  SetLength(Result.Fields, Length(AFields));
  for I := 0 to High(AFields) do
    Result.Fields[I] := AFields[I];

  EnsureIndexTree().Put(IndexDefKey(ACollection, AName),
    EncodeIndexDef(Result));
  SyncIndexTreeRoot();
end;

function TSuzuneCatalog.DeleteIndexDef(const ACollection, AName: string): Boolean;
begin
  if FIndexRoot = 0 then
  begin
    Result := False;
    Exit;
  end;
  Result := EnsureIndexTree().Delete(IndexDefKey(ACollection, AName));
  if Result then
    SyncIndexTreeRoot();
end;

procedure TSuzuneCatalog.UpdateIndexDef(const ADef: TIndexDef);
begin
  if (ADef.EncodingVersion <> IndexEncodingLegacy) and
     (ADef.EncodingVersion <> IndexEncodingExact) then
    raise ESuzuneError.Create('Unsupported index encoding version');
  EnsureIndexTree().Put(IndexDefKey(ADef.Collection, ADef.Name),
    EncodeIndexDef(ADef));
  SyncIndexTreeRoot();
end;

procedure TSuzuneCatalog.GetIndexes(const ACollection: string;
  var ADefs: TIndexDefArray);
var
  Tree: TSuzuneBTree;
  Key, Raw: string;
  More: Boolean;
  Def: TIndexDef;
begin
  SetLength(ADefs, 0);
  if FIndexRoot = 0 then Exit;

  Tree := EnsureIndexTree();
  More := Tree.First(Key, Raw);
  while More do
  begin
    Def := DecodeIndexDef(Raw);
    if Def.Collection = ACollection then
    begin
      SetLength(ADefs, Length(ADefs) + 1);
      ADefs[High(ADefs)] := Def;
    end;
    More := Tree.Next(Key, Raw);
  end;
end;

end.
