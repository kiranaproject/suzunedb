unit Suzune.Index.Test;

// Tests for exact numeric secondary index keys and index rebuilds.

interface

uses
  SysUtils, Classes, Json.Types, Json.Reader, blaise.testing,
  Suzune.Types, Suzune.Errors, Suzune.Database, Suzune.Catalog,
  Suzune.Collection, Suzune.Index, Suzune.BTree;

type
  TSuzuneIndexTest = class(TTestCase)
  private
    FPath: string;
    FWalPath: string;
    procedure DeleteDatabaseFiles();
  protected
    procedure SetUp(); override;
    procedure TearDown(); override;
  published
    procedure TestExactNumericIndexEncoding();
    procedure TestExactNumericUniqueIndex();
    procedure TestNumericCrossTypeComparison();
    procedure TestNonFiniteNumbers();
    procedure TestRebuildIndexes();
    procedure TestLegacyIndexUpgradeAndRollback();
    procedure TestLegacyUniqueIndexUpgrade();
    procedure TestRebuildFailureLeavesIndexIntact();
  end;

implementation

function DocRaw(const ADocJSON, AField: string): string;
var
  Parsed: TJSONData;
  Value: TJSONData;
begin
  Parsed := GetJSON(ADocJSON);
  Value := TJSONObject(Parsed).FindPath(AField);
  if Value = nil then
    Result := '<missing>'
  else
    Result := Value.AsJSON();
end;

function DocFieldInt(const ADocJSON, AField: string): Int64;
var
  Parsed: TJSONData;
  Value: TJSONData;
begin
  Parsed := GetJSON(ADocJSON);
  Value := TJSONObject(Parsed).FindPath(AField);
  if Value = nil then
    Result := 0
  else
    Result := Value.AsInt64;
end;

function IdList(ACursor: TSuzuneDocumentCursor): string;
var
  DocJSON: string;
  Parsed: TJSONData;
begin
  Result := '';
  ACursor.Reset();
  while ACursor.Next(DocJSON) do
  begin
    Parsed := GetJSON(DocJSON);
    if Result <> '' then
      Result := Result + ',';
    Result := Result + TJSONObject(Parsed).Strings['_id'];
  end;
end;

function IdRawList(ACursor: TSuzuneDocumentCursor): string;
var
  DocJSON: string;
begin
  Result := '';
  ACursor.Reset();
  while ACursor.Next(DocJSON) do
  begin
    if Result <> '' then
      Result := Result + ',';
    Result := Result + DocRaw(DocJSON, '_id');
  end;
end;

function IntFieldList(ACursor: TSuzuneDocumentCursor;
  const AField: string): string;
var
  DocJSON: string;
begin
  Result := '';
  ACursor.Reset();
  while ACursor.Next(DocJSON) do
  begin
    if Result <> '' then
      Result := Result + ',';
    Result := Result + IntToStr(DocFieldInt(DocJSON, AField));
  end;
end;

function DefByName(const ADefs: TIndexDefArray; const AName: string): TIndexDef;
var
  I: Int;
begin
  for I := 0 to High(ADefs) do
    if ADefs[I].Name = AName then
    begin
      Result := ADefs[I];
      Exit;
    end;
  raise ESuzuneError.Create('Test index not found: ' + AName);
end;

// Build an index tree whose numeric keys use the legacy Float64 encoding,
// as a database written before exact numeric keys would have stored them.
function BuildLegacyIndexRoot(ATx: TSuzuneTransaction;
  const ADocs: array of string; const ADocKeys: array of string;
  const AFields: array of string; ASparse: Boolean): TPageNo;
var
  Tree: TSuzuneBTree;
  I, J: Int;
  Parsed: TJSONData;
  Keys, Posting: TStringList;
  Raw: string;
begin
  Tree := TSuzuneBTree.Create(ATx, 0);
  for I := 0 to High(ADocs) do
  begin
    Parsed := GetJSON(ADocs[I]);
    Keys := EncodeCompositeIndexKeys(TJSONObject(Parsed), AFields, ASparse,
      IndexEncodingLegacy);
    for J := 0 to Keys.Count - 1 do
    begin
      Posting := TStringList.Create();
      if Tree.Get(Keys[J], Raw) then
        DecodePostingList(Raw, Posting);
      if Posting.IndexOf(ADocKeys[I]) < 0 then
        Posting.Add(ADocKeys[I]);
      Tree.Put(Keys[J], EncodePostingList(Posting));
    end;
  end;
  Result := Tree.RootPage();
end;

procedure TSuzuneIndexTest.SetUp();
begin
  FPath := GetCurrentDir() + DirectorySeparator + 'suzune_index_test_' +
    IntToStr(GetProcessID()) + '.db';
  FWalPath := FPath + '-wal';
  DeleteDatabaseFiles();
end;

procedure TSuzuneIndexTest.TearDown();
begin
  DeleteDatabaseFiles();
end;

procedure TSuzuneIndexTest.DeleteDatabaseFiles();
begin
  if FileExists(FPath) then
    DeleteFile(FPath);
  if FileExists(FWalPath) then
    DeleteFile(FWalPath);
end;

procedure TSuzuneIndexTest.TestExactNumericIndexEncoding();
var
  Db: TSuzuneDatabase;
  Tx: TSuzuneTransaction;
  Cat: TSuzuneCatalog;
  Col: TSuzuneCollection;
  Def: TTableDef;
  IndexDef: TIndexDef;
  Cursor: TSuzuneDocumentCursor;
begin
  Db := TSuzuneDatabase.Create(FPath);
  try
    Tx := Db.BeginWrite();
    try
      Cat := TSuzuneCatalog.Create(Tx);
      Def := Cat.CreateCollection('exactnums');
      Col := TSuzuneCollection.Create(Tx, Cat, Def);

      Col.InsertOne('{"_id":"a","n":9007199254740992}');
      Col.InsertOne('{"_id":"b","n":9007199254740993}');
      Col.InsertOne('{"_id":"c","n":9007199254740994}');
      Col.InsertOne('{"_id":"d","n":9007199254740996}');
      Col.InsertOne('{"_id":"e","n":9007199254740992.0}');
      Col.InsertOne('{"_id":"f","n":2}');
      Col.InsertOne('{"_id":"g","n":2.0}');
      Col.InsertOne('{"_id":"h","n":-9007199254740993}');
      Col.InsertOne('{"_id":"i","n":-9007199254740992.0}');
      Col.InsertOne('{"_id":"j","n":-2.5}');
      Col.InsertOne('{"_id":"k","n":-2}');

      IndexDef := Col.CreateIndex('n_idx', 'n');
      AssertEquals('new index uses exact encoding', Int32(IndexEncodingExact),
        Int32(IndexDef.EncodingVersion));

      AssertEquals('large int equality', Int32(1),
        Int32(Col.Count('{"n":9007199254740993}')));
      AssertEquals('large int equality used index', 'n_idx',
        Col.LastIndexUsed());
      AssertEquals('int and integral float share equality', Int32(2),
        Int32(Col.Count('{"n":9007199254740992.0}')));
      AssertEquals('int and integral float equality used index', 'n_idx',
        Col.LastIndexUsed());
      AssertEquals('int equality spans float', Int32(2),
        Int32(Col.Count('{"n":2}')));
      AssertEquals('float equality spans int', Int32(2),
        Int32(Col.Count('{"n":2.0}')));
      AssertEquals('negative large int equality', Int32(1),
        Int32(Col.Count('{"n":-9007199254740993}')));
      AssertEquals('negative large float equality', Int32(1),
        Int32(Col.Count('{"n":-9007199254740992.0}')));

      AssertEquals('large strict gt', Int32(3),
        Int32(Col.Count('{"n":{"$gt":9007199254740992}}')));
      AssertEquals('large strict gt used index', 'n_idx',
        Col.LastIndexUsed());
      AssertEquals('large gte', Int32(3),
        Int32(Col.Count('{"n":{"$gte":9007199254740993}}')));
      AssertEquals('large lte', Int32(9),
        Int32(Col.Count('{"n":{"$lte":9007199254740993}}')));
      AssertEquals('large lt', Int32(8),
        Int32(Col.Count('{"n":{"$lt":9007199254740993}}')));
      AssertEquals('negative large gt', Int32(10),
        Int32(Col.Count('{"n":{"$gt":-9007199254740993}}')));
      AssertEquals('negative large lt', Int32(1),
        Int32(Col.Count('{"n":{"$lt":-9007199254740992}}')));
      AssertEquals('negative large lte', Int32(2),
        Int32(Col.Count('{"n":{"$lte":-9007199254740992}}')));
      AssertEquals('int/float boundary gt', Int32(5),
        Int32(Col.Count('{"n":{"$gt":2}}')));
      AssertEquals('int/float boundary lt', Int32(6),
        Int32(Col.Count('{"n":{"$lt":2.5}}')));
      AssertEquals('int/float boundary gte', Int32(7),
        Int32(Col.Count('{"n":{"$gte":2.0}}')));
      AssertEquals('int/float boundary lte', Int32(6),
        Int32(Col.Count('{"n":{"$lte":2.0}}')));
      AssertEquals('exact numeric in', Int32(4),
        Int32(Col.Count('{"n":{"$in":[9007199254740993,' +
        '9007199254740994,9007199254740992.0]}}')));

      Cursor := Col.Find('{}').Sort('{"n":1,"_id":1}');
      AssertEquals('exact numeric sort',
        'h,i,j,k,f,g,a,e,b,c,d', IdList(Cursor));

      Tx.Commit();
    finally
      Tx.Rollback();
    end;
  finally
    Db.Close();
  end;
end;

procedure TSuzuneIndexTest.TestExactNumericUniqueIndex();
var
  Db: TSuzuneDatabase;
  Tx: TSuzuneTransaction;
  Cat: TSuzuneCatalog;
  Col: TSuzuneCollection;
  Def: TTableDef;
  Caught: Boolean;
begin
  Db := TSuzuneDatabase.Create(FPath);
  try
    Tx := Db.BeginWrite();
    try
      Cat := TSuzuneCatalog.Create(Tx);
      Def := Cat.CreateCollection('exactuniq');
      Col := TSuzuneCollection.Create(Tx, Cat, Def);

      Col.InsertOne('{"_id":"a","n":9007199254740992}');
      Col.InsertOne('{"_id":"b","n":9007199254740993}');
      Col.InsertOne('{"_id":"c","n":9007199254740994}');
      Col.InsertOne('{"_id":"d","n":9007199254740996}');
      Col.InsertOne('{"_id":"e","n":-9007199254740993}');
      Col.InsertOne('{"_id":"f","n":-9007199254740992}');
      Col.InsertOne('{"_id":"g","n":2}');

      // Distinct integers that round to the same Float64 must not collide.
      Col.CreateUniqueIndex('u_n', 'n');

      Caught := False;
      try
        Col.InsertOne('{"_id":"dup1","n":9007199254740993}');
      except
        on E: ESuzuneDuplicateKeyError do Caught := True;
      end;
      AssertTrue('large duplicate rejected', Caught);

      Caught := False;
      try
        Col.InsertOne('{"_id":"dup2","n":9007199254740992.0}');
      except
        on E: ESuzuneDuplicateKeyError do Caught := True;
      end;
      AssertTrue('integral float duplicate rejected', Caught);

      Caught := False;
      try
        Col.InsertOne('{"_id":"dup3","n":2.0}');
      except
        on E: ESuzuneDuplicateKeyError do Caught := True;
      end;
      AssertTrue('small int/float duplicate rejected', Caught);

      Caught := False;
      try
        Col.InsertOne('{"_id":"dup4","n":-9007199254740992.0}');
      except
        on E: ESuzuneDuplicateKeyError do Caught := True;
      end;
      AssertTrue('negative int/float duplicate rejected', Caught);

      // Distinct value in the same Float64 bucket is allowed.
      Col.InsertOne('{"_id":"i","n":9007199254740995}');

      // Int64 boundary values: 2^63-1 and 2^63-2 both round to 2^63 but
      // are distinct integers; the float 2^63 is larger than both.
      Col.InsertOne('{"_id":"j","n":9223372036854775807}');
      Col.InsertOne('{"_id":"k","n":9223372036854775806}');
      Col.InsertOne('{"_id":"l","n":-9223372036854775808}');
      // This exponent literal parses to exactly 2^63 in the JSON number
      // parser (the decimal spelling 9223372036854775808.0 does not).
      Col.InsertOne('{"_id":"m","n":9.223372036854776e18}');

      AssertEquals('distinct rounded int allowed', Int32(1),
        Int32(Col.Count('{"n":9007199254740995}')));
      AssertEquals('int64 max equality', Int32(1),
        Int32(Col.Count('{"n":9223372036854775807}')));
      AssertEquals('int64 max-1 equality', Int32(1),
        Int32(Col.Count('{"n":9223372036854775806}')));
      AssertEquals('int64 min equality', Int32(1),
        Int32(Col.Count('{"n":-9223372036854775808}')));
      AssertEquals('float int64 min equality', Int32(1),
        Int32(Col.Count('{"n":-9.223372036854776e18}')));
      AssertEquals('float 2^63 equality', Int32(1),
        Int32(Col.Count('{"n":9.223372036854776e18}')));
      AssertEquals('gt int64 max-1 matches max and 2^63 float', Int32(2),
        Int32(Col.Count('{"n":{"$gt":9223372036854775806}}')));
      AssertEquals('gt int64 max matches 2^63 float', Int32(1),
        Int32(Col.Count('{"n":{"$gt":9223372036854775807}}')));
      AssertEquals('gte float 2^63', Int32(1),
        Int32(Col.Count('{"n":{"$gte":9.223372036854776e18}}')));
      AssertEquals('lte int64 max excludes 2^63 float', Int32(11),
        Int32(Col.Count('{"n":{"$lte":9223372036854775807}}')));

      Caught := False;
      try
        Col.InsertOne('{"_id":"dup5","n":9223372036854775807}');
      except
        on E: ESuzuneDuplicateKeyError do Caught := True;
      end;
      AssertTrue('duplicate int64 max rejected', Caught);

      Caught := False;
      try
        Col.InsertOne('{"_id":"dup6","n":9.223372036854776e18}');
      except
        on E: ESuzuneDuplicateKeyError do Caught := True;
      end;
      AssertTrue('duplicate float 2^63 rejected', Caught);

      Caught := False;
      try
        Col.InsertOne('{"_id":"dup7","n":-9.223372036854776e18}');
      except
        on E: ESuzuneDuplicateKeyError do Caught := True;
      end;
      AssertTrue('duplicate float int64 min rejected', Caught);

      Caught := False;
      try
        Col.UpdateOne('{"_id":"c"}', '{"$set":{"n":9007199254740993}}');
      except
        on E: ESuzuneDuplicateKeyError do Caught := True;
      end;
      AssertTrue('duplicate update rejected', Caught);

      Tx.Commit();
    finally
      Tx.Rollback();
    end;
  finally
    Db.Close();
  end;
end;

procedure TSuzuneIndexTest.TestNumericCrossTypeComparison();
var
  Db: TSuzuneDatabase;
  Tx: TSuzuneTransaction;
  Cat: TSuzuneCatalog;
  Col: TSuzuneCollection;
  Def: TTableDef;
  Cursor: TSuzuneDocumentCursor;
begin
  Db := TSuzuneDatabase.Create(FPath);
  try
    Tx := Db.BeginWrite();
    try
      Cat := TSuzuneCatalog.Create(Tx);
      Def := Cat.CreateCollection('cross');
      Col := TSuzuneCollection.Create(Tx, Cat, Def);

      Col.InsertOne('{"_id":"a","n":9007199254740993}');
      Col.InsertOne('{"_id":"b","n":9007199254740992.0}');
      Col.InsertOne('{"_id":"c","n":2}');
      Col.InsertOne('{"_id":"d","n":2.5}');
      Col.InsertOne('{"_id":"e","n":-2}');
      Col.InsertOne('{"_id":"f","n":-2.5}');
      Col.InsertOne('{"_id":"g","n":9007199254740994.0}');
      Col.InsertOne('{"_id":"h","n":-9007199254740993}');
      Col.InsertOne('{"_id":"i","n":-9007199254740992.0}');
      Col.InsertOne('{"_id":"j","n":2.0}');
      Col.InsertOne('{"_id":"k","n":9007199254740994}');
      Col.InsertOne('{"_id":"l","n":9007199254740992}');

      // Without an index the filter comparison itself must be exact.
      AssertEquals('scan large int vs float equality', Int32(2),
        Int32(Col.Count('{"n":9007199254740992.0}')));
      AssertEquals('scan large int equality', Int32(1),
        Int32(Col.Count('{"n":9007199254740993}')));
      AssertEquals('scan int/float small equality', Int32(2),
        Int32(Col.Count('{"n":2}')));
      AssertEquals('scan large gt over rounded float', Int32(3),
        Int32(Col.Count('{"n":{"$gt":9007199254740992.0}}')));
      AssertEquals('scan large gte over rounded float', Int32(5),
        Int32(Col.Count('{"n":{"$gte":9007199254740992.0}}')));
      AssertEquals('scan large lt exact integer', Int32(9),
        Int32(Col.Count('{"n":{"$lt":9007199254740993}}')));
      AssertEquals('scan boundary lt', Int32(4),
        Int32(Col.Count('{"n":{"$lt":2.0}}')));
      AssertEquals('scan boundary lte', Int32(6),
        Int32(Col.Count('{"n":{"$lte":2.0}}')));
      AssertEquals('scan boundary gt', Int32(6),
        Int32(Col.Count('{"n":{"$gt":2.0}}')));
      AssertEquals('scan boundary gte', Int32(8),
        Int32(Col.Count('{"n":{"$gte":2}}')));
      AssertEquals('scan negative large gt', Int32(11),
        Int32(Col.Count('{"n":{"$gt":-9007199254740993}}')));
      AssertEquals('scan negative large lte', Int32(2),
        Int32(Col.Count('{"n":{"$lte":-9007199254740992.0}}')));
      AssertEquals('scan exact numeric in', Int32(5),
        Int32(Col.Count('{"n":{"$in":[9007199254740993,' +
        '9007199254740992.0,2]}}')));

      Cursor := Col.Find('{}').Sort('{"n":1,"_id":1}');
      AssertEquals('scan cross-type sort',
        'h,i,f,e,c,j,d,b,l,a,g,k', IdList(Cursor));

      Col.CreateIndex('n_idx', 'n');

      AssertEquals('indexed large int vs float equality', Int32(2),
        Int32(Col.Count('{"n":9007199254740992.0}')));
      AssertEquals('indexed equality used index', 'n_idx',
        Col.LastIndexUsed());
      AssertEquals('indexed large int equality', Int32(1),
        Int32(Col.Count('{"n":9007199254740993}')));
      AssertEquals('indexed large gt over rounded float', Int32(3),
        Int32(Col.Count('{"n":{"$gt":9007199254740992.0}}')));
      AssertEquals('indexed large gt used index', 'n_idx',
        Col.LastIndexUsed());
      AssertEquals('indexed large lt exact integer', Int32(9),
        Int32(Col.Count('{"n":{"$lt":9007199254740993}}')));
      AssertEquals('indexed boundary gt', Int32(6),
        Int32(Col.Count('{"n":{"$gt":2.0}}')));
      AssertEquals('indexed exact numeric in', Int32(5),
        Int32(Col.Count('{"n":{"$in":[9007199254740993,' +
        '9007199254740992.0,2]}}')));

      Cursor := Col.Find('{}').Sort('{"n":1,"_id":1}');
      AssertEquals('indexed cross-type sort',
        'h,i,f,e,c,j,d,b,l,a,g,k', IdList(Cursor));

      Cursor := Col.Aggregate(
        '[{"$group":{"_id":"$n","c":{"$sum":1}}}]');
      AssertEquals('exact numeric group count', Int32(9),
        Int32(Cursor.Count()));
      AssertEquals('exact numeric group ids',
        '-9007199254740993,-9007199254740992.0,-2.5,-2,2,2.5,' +
        '9007199254740992.0,9007199254740993,9007199254740994.0',
        IdRawList(Cursor));
      AssertEquals('exact numeric group counts', '1,1,1,1,2,1,2,1,2',
        IntFieldList(Cursor, 'c'));

      Tx.Commit();
    finally
      Tx.Rollback();
    end;
  finally
    Db.Close();
  end;
end;

procedure TSuzuneIndexTest.TestNonFiniteNumbers();
var
  Db: TSuzuneDatabase;
  Tx: TSuzuneTransaction;
  Cat: TSuzuneCatalog;
  Col: TSuzuneCollection;
  Def: TTableDef;
  Cursor: TSuzuneDocumentCursor;
begin
  Db := TSuzuneDatabase.Create(FPath);
  try
    Tx := Db.BeginWrite();
    try
      Cat := TSuzuneCatalog.Create(Tx);
      Def := Cat.CreateCollection('nonfinite');
      Col := TSuzuneCollection.Create(Tx, Cat, Def);
      Col.InsertOne('{"_id":"five","n":5}');
      // 0 * Inf overflows to NaN in the JSON parser.
      Col.InsertOne('{"_id":"nan","n":0e400}');

      AssertEquals('scan gte excludes NaN', Int32(1),
        Int32(Col.Count('{"n":{"$gte":5}}')));
      AssertEquals('scan lte NaN operand', Int32(0),
        Int32(Col.Count('{"n":{"$lte":0e400}}')));
      AssertEquals('scan equality NaN operand', Int32(0),
        Int32(Col.Count('{"n":0e400}')));
      AssertEquals('scan lt excludes NaN', Int32(1),
        Int32(Col.Count('{"n":{"$lt":10}}')));
      Cursor := Col.Find('{}').Sort('{"n":1,"_id":1}');
      AssertEquals('scan NaN sorts last', 'five,nan', IdList(Cursor));

      Col.CreateIndex('n_idx', 'n');

      AssertEquals('indexed gte excludes NaN', Int32(1),
        Int32(Col.Count('{"n":{"$gte":5}}')));
      AssertEquals('indexed gte used index', 'n_idx', Col.LastIndexUsed());
      AssertEquals('indexed lte NaN operand', Int32(0),
        Int32(Col.Count('{"n":{"$lte":0e400}}')));
      AssertEquals('indexed equality NaN operand', Int32(0),
        Int32(Col.Count('{"n":0e400}')));
      AssertEquals('indexed lt excludes NaN', Int32(1),
        Int32(Col.Count('{"n":{"$lt":10}}')));
      Cursor := Col.Find('{}').Sort('{"n":1,"_id":1}');
      AssertEquals('indexed NaN sorts last', 'five,nan', IdList(Cursor));

      Tx.Commit();
    finally
      Tx.Rollback();
    end;
  finally
    Db.Close();
  end;
end;

procedure TSuzuneIndexTest.TestRebuildIndexes();
var
  Db: TSuzuneDatabase;
  Tx: TSuzuneTransaction;
  Cat: TSuzuneCatalog;
  Col, ColEmpty: TSuzuneCollection;
  Def, DefEmpty: TTableDef;
  Defs: TIndexDefArray;
  IndexDef: TIndexDef;
  OldRoot: TPageNo;
  Caught: Boolean;
  I: Int;
begin
  Db := TSuzuneDatabase.Create(FPath);
  try
    Tx := Db.BeginWrite();
    try
      Cat := TSuzuneCatalog.Create(Tx);
      Def := Cat.CreateCollection('rebuild');
      Col := TSuzuneCollection.Create(Tx, Cat, Def);
      DefEmpty := Cat.CreateCollection('emptycoll');
      ColEmpty := TSuzuneCollection.Create(Tx, Cat, DefEmpty);

      Col.InsertOne('{"_id":"r1","n":1,"s":"a","k":10}');
      Col.InsertOne('{"_id":"r2","n":2,"s":"b","k":20}');
      Col.InsertOne('{"_id":"r3","n":2,"s":"c","k":30}');
      IndexDef := Col.CreateIndex('n_idx', 'n');
      Col.CreateIndex('s_idx', 's');
      Col.CreateUniqueIndex('k_idx', 'k');

      AssertEquals('rebuild all on empty collection', Int32(0),
        Int32(ColEmpty.RebuildIndexes()));

      Defs := Col.IndexDefinitions();
      AssertEquals('created index count', Int32(3), Int32(Length(Defs)));
      for I := 0 to High(Defs) do
        AssertEquals('created index is exact', Int32(IndexEncodingExact),
          Int32(Defs[I].EncodingVersion));

      AssertEquals('pre-rebuild equality', Int32(2),
        Int32(Col.Count('{"n":2}')));
      AssertEquals('pre-rebuild equality used index', 'n_idx',
        Col.LastIndexUsed());
      AssertEquals('pre-rebuild unique equality', Int32(1),
        Int32(Col.Count('{"k":20}')));
      AssertEquals('pre-rebuild unique used index', 'k_idx',
        Col.LastIndexUsed());

      AssertFalse('rebuilding missing index', Col.RebuildIndex('missing'));

      OldRoot := IndexDef.RootPage;
      AssertTrue('rebuild one index', Col.RebuildIndex('n_idx'));
      Defs := Col.IndexDefinitions();
      IndexDef := DefByName(Defs, 'n_idx');
      AssertEquals('rebuild keeps exact encoding', Int32(IndexEncodingExact),
        Int32(IndexDef.EncodingVersion));
      AssertTrue('rebuild replaces index tree', IndexDef.RootPage <> OldRoot);

      AssertEquals('post-rebuild equality', Int32(2),
        Int32(Col.Count('{"n":2}')));
      AssertEquals('post-rebuild equality used index', 'n_idx',
        Col.LastIndexUsed());
      AssertEquals('post-rebuild range', Int32(2),
        Int32(Col.Count('{"n":{"$gte":2}}')));

      Col.InsertOne('{"_id":"r4","n":3,"s":"a","k":40}');
      AssertEquals('insert after rebuild', Int32(1),
        Int32(Col.Count('{"n":3}')));
      AssertEquals('insert after rebuild used index', 'n_idx',
        Col.LastIndexUsed());
      AssertTrue('delete after rebuild', Col.DeleteOne('{"_id":"r4"}'));
      AssertEquals('delete after rebuild count', Int32(0),
        Int32(Col.Count('{"n":3}')));

      AssertEquals('rebuild all count', Int32(3),
        Int32(Col.RebuildIndexes()));
      Defs := Col.IndexDefinitions();
      AssertEquals('rebuilt index count', Int32(3), Int32(Length(Defs)));
      for I := 0 to High(Defs) do
        AssertEquals('rebuilt index is exact', Int32(IndexEncodingExact),
          Int32(Defs[I].EncodingVersion));

      Caught := False;
      try
        Col.InsertOne('{"_id":"dup","n":9,"s":"z","k":10}');
      except
        on E: ESuzuneDuplicateKeyError do Caught := True;
      end;
      AssertTrue('rebuilt unique index enforced', Caught);

      Tx.Commit();
    finally
      Tx.Rollback();
    end;
  finally
    Db.Close();
  end;

  Db := TSuzuneDatabase.Create(FPath);
  try
    Tx := Db.BeginRead();
    try
      Cat := TSuzuneCatalog.Create(Tx);
      AssertTrue('rebuild collection survives',
        Cat.FindCollection('rebuild', Def));
      Col := TSuzuneCollection.Create(Tx, Cat, Def);
      Defs := Col.IndexDefinitions();
      AssertEquals('reopened index count', Int32(3), Int32(Length(Defs)));
      for I := 0 to High(Defs) do
        AssertEquals('reopened encoding persisted', Int32(IndexEncodingExact),
          Int32(Defs[I].EncodingVersion));
      AssertEquals('reopened equality', Int32(2),
        Int32(Col.Count('{"n":2}')));
      AssertEquals('reopened equality used index', 'n_idx',
        Col.LastIndexUsed());
      AssertEquals('reopened unique equality', Int32(1),
        Int32(Col.Count('{"k":20}')));

      Caught := False;
      try
        Col.RebuildIndex('n_idx');
      except
        on E: ESuzuneStateError do Caught := True;
      end;
      AssertTrue('read-only rebuild rejected', Caught);

      Caught := False;
      try
        Col.RebuildIndexes();
      except
        on E: ESuzuneStateError do Caught := True;
      end;
      AssertTrue('read-only rebuild all rejected', Caught);

      Tx.Commit();
    finally
      Tx.Rollback();
    end;
  finally
    Db.Close();
  end;
end;

procedure TSuzuneIndexTest.TestLegacyIndexUpgradeAndRollback();
var
  Db: TSuzuneDatabase;
  Tx: TSuzuneTransaction;
  Cat: TSuzuneCatalog;
  Col: TSuzuneCollection;
  Def: TTableDef;
  Defs: TIndexDefArray;
  IndexDef: TIndexDef;
  Root: TPageNo;
  Fields: TStringArray;
begin
  Db := TSuzuneDatabase.Create(FPath);
  try
    Tx := Db.BeginWrite();
    try
      Cat := TSuzuneCatalog.Create(Tx);
      Def := Cat.CreateCollection('legacyup');
      Col := TSuzuneCollection.Create(Tx, Cat, Def);
      Col.InsertOne('{"_id":"a","n":9007199254740992}');
      Col.InsertOne('{"_id":"b","n":9007199254740993}');
      Col.InsertOne('{"_id":"c","n":2}');

      Root := BuildLegacyIndexRoot(Tx,
        ['{"_id":"a","n":9007199254740992}',
         '{"_id":"b","n":9007199254740993}',
         '{"_id":"c","n":2}'],
        ['sa', 'sb', 'sc'], ['n'], False);
      SetLength(Fields, 1);
      Fields[0] := 'n';
      IndexDef := Cat.RegisterIndexDef('legacyup', 'n_idx', Fields, False,
        False, Root, IndexEncodingLegacy);
      Tx.Commit();
    finally
      Tx.Rollback();
    end;
  finally
    Db.Close();
  end;

  // Rebuild inside a write transaction, then roll back: the old definition
  // and tree must still be intact afterwards.
  Db := TSuzuneDatabase.Create(FPath);
  try
    Tx := Db.BeginWrite();
    try
      Cat := TSuzuneCatalog.Create(Tx);
      AssertTrue('legacy collection found',
        Cat.FindCollection('legacyup', Def));
      Col := TSuzuneCollection.Create(Tx, Cat, Def);
      Defs := Col.IndexDefinitions();
      IndexDef := DefByName(Defs, 'n_idx');
      AssertEquals('legacy encoding decoded', Int32(IndexEncodingLegacy),
        Int32(IndexDef.EncodingVersion));
      AssertEquals('legacy root preserved', Int32(Root),
        Int32(IndexDef.RootPage));

      AssertEquals('legacy query is exact',
        Int32(1), Int32(Col.Count('{"n":9007199254740993}')));
      AssertEquals('legacy index used', 'n_idx', Col.LastIndexUsed());

      AssertTrue('rebuild legacy index', Col.RebuildIndex('n_idx'));
      Defs := Col.IndexDefinitions();
      IndexDef := DefByName(Defs, 'n_idx');
      AssertEquals('upgraded encoding', Int32(IndexEncodingExact),
        Int32(IndexDef.EncodingVersion));
      AssertTrue('upgraded root changed', IndexDef.RootPage <> Root);
      AssertEquals('upgraded query', Int32(1),
        Int32(Col.Count('{"n":9007199254740993}')));
      AssertEquals('upgraded index used', 'n_idx', Col.LastIndexUsed());

      Tx.Rollback();
    finally
      Tx.Rollback();
    end;
  finally
    Db.Close();
  end;

  Db := TSuzuneDatabase.Create(FPath);
  try
    Tx := Db.BeginRead();
    try
      Cat := TSuzuneCatalog.Create(Tx);
      AssertTrue('legacy collection survives rollback',
        Cat.FindCollection('legacyup', Def));
      Col := TSuzuneCollection.Create(Tx, Cat, Def);
      Defs := Col.IndexDefinitions();
      IndexDef := DefByName(Defs, 'n_idx');
      AssertEquals('rollback keeps legacy encoding',
        Int32(IndexEncodingLegacy), Int32(IndexDef.EncodingVersion));
      AssertEquals('rollback keeps legacy root', Int32(Root),
        Int32(IndexDef.RootPage));
      AssertEquals('rollback query still works', Int32(1),
        Int32(Col.Count('{"n":9007199254740993}')));
      AssertEquals('rollback index still used', 'n_idx',
        Col.LastIndexUsed());
      Tx.Commit();
    finally
      Tx.Rollback();
    end;
  finally
    Db.Close();
  end;

  // Now rebuild and commit: the exact encoding must persist.
  Db := TSuzuneDatabase.Create(FPath);
  try
    Tx := Db.BeginWrite();
    try
      Cat := TSuzuneCatalog.Create(Tx);
      Cat.FindCollection('legacyup', Def);
      Col := TSuzuneCollection.Create(Tx, Cat, Def);
      AssertTrue('rebuild legacy index again', Col.RebuildIndex('n_idx'));
      Tx.Commit();
    finally
      Tx.Rollback();
    end;
  finally
    Db.Close();
  end;

  Db := TSuzuneDatabase.Create(FPath);
  try
    Tx := Db.BeginRead();
    try
      Cat := TSuzuneCatalog.Create(Tx);
      Cat.FindCollection('legacyup', Def);
      Col := TSuzuneCollection.Create(Tx, Cat, Def);
      Defs := Col.IndexDefinitions();
      IndexDef := DefByName(Defs, 'n_idx');
      AssertEquals('persisted exact encoding', Int32(IndexEncodingExact),
        Int32(IndexDef.EncodingVersion));
      AssertTrue('persisted upgraded root', IndexDef.RootPage <> Root);
      AssertEquals('persisted query', Int32(1),
        Int32(Col.Count('{"n":9007199254740993}')));
      AssertEquals('persisted index used', 'n_idx', Col.LastIndexUsed());
      Tx.Commit();
    finally
      Tx.Rollback();
    end;
  finally
    Db.Close();
  end;
end;

procedure TSuzuneIndexTest.TestLegacyUniqueIndexUpgrade();
var
  Db: TSuzuneDatabase;
  Tx: TSuzuneTransaction;
  Cat: TSuzuneCatalog;
  Col: TSuzuneCollection;
  Def: TTableDef;
  Defs: TIndexDefArray;
  IndexDef: TIndexDef;
  Root: TPageNo;
  Caught: Boolean;
begin
  Db := TSuzuneDatabase.Create(FPath);
  try
    Tx := Db.BeginWrite();
    try
      Cat := TSuzuneCatalog.Create(Tx);
      Def := Cat.CreateCollection('legacyuniq');
      Col := TSuzuneCollection.Create(Tx, Cat, Def);
      Col.InsertOne('{"_id":"u1","n":9007199254740992}');
      Root := BuildLegacyIndexRoot(Tx,
        ['{"_id":"u1","n":9007199254740992}'], ['su1'], ['n'], False);
      IndexDef := Cat.RegisterIndexDef('legacyuniq', 'u_idx', ['n'], True,
        False, Root, IndexEncodingLegacy);
      Tx.Commit();
    finally
      Tx.Rollback();
    end;
  finally
    Db.Close();
  end;

  Db := TSuzuneDatabase.Create(FPath);
  try
    Tx := Db.BeginWrite();
    try
      Cat := TSuzuneCatalog.Create(Tx);
      AssertTrue('legacy unique collection found',
        Cat.FindCollection('legacyuniq', Def));
      Col := TSuzuneCollection.Create(Tx, Cat, Def);
      Defs := Col.IndexDefinitions();
      IndexDef := DefByName(Defs, 'u_idx');
      AssertEquals('legacy unique encoding', Int32(IndexEncodingLegacy),
        Int32(IndexDef.EncodingVersion));
      AssertTrue('legacy unique flag', IndexDef.Unique);

      // Legacy Float64 keys merge 2^53 and 2^53+1, so the unique index
      // rejects the distinct integer.
      Caught := False;
      try
        Col.InsertOne('{"_id":"u2","n":9007199254740993}');
      except
        on E: ESuzuneDuplicateKeyError do Caught := True;
      end;
      AssertTrue('legacy unique collision', Caught);
      AssertEquals('legacy unique leaves one doc', Int32(1),
        Int32(Col.Count('{}')));

      AssertTrue('rebuild legacy unique', Col.RebuildIndex('u_idx'));
      Defs := Col.IndexDefinitions();
      IndexDef := DefByName(Defs, 'u_idx');
      AssertEquals('unique upgraded encoding', Int32(IndexEncodingExact),
        Int32(IndexDef.EncodingVersion));
      AssertTrue('unique upgraded root', IndexDef.RootPage <> Root);

      // After the exact rebuild the distinct integer is accepted.
      Col.InsertOne('{"_id":"u2","n":9007199254740993}');
      AssertEquals('exact key query', Int32(1),
        Int32(Col.Count('{"n":9007199254740993}')));
      AssertEquals('exact key used index', 'u_idx', Col.LastIndexUsed());
      AssertEquals('old key query remains unique', Int32(1),
        Int32(Col.Count('{"n":9007199254740992.0}')));

      Caught := False;
      try
        Col.InsertOne('{"_id":"u3","n":9007199254740993}');
      except
        on E: ESuzuneDuplicateKeyError do Caught := True;
      end;
      AssertTrue('rebuilt unique rejects duplicate', Caught);

      Tx.Commit();
    finally
      Tx.Rollback();
    end;
  finally
    Db.Close();
  end;

  Db := TSuzuneDatabase.Create(FPath);
  try
    Tx := Db.BeginRead();
    try
      Cat := TSuzuneCatalog.Create(Tx);
      Cat.FindCollection('legacyuniq', Def);
      Col := TSuzuneCollection.Create(Tx, Cat, Def);
      Defs := Col.IndexDefinitions();
      IndexDef := DefByName(Defs, 'u_idx');
      AssertEquals('unique exact encoding persisted',
        Int32(IndexEncodingExact), Int32(IndexDef.EncodingVersion));
      AssertEquals('reopened exact key query', Int32(1),
        Int32(Col.Count('{"n":9007199254740993}')));
      AssertEquals('reopened exact key used index', 'u_idx',
        Col.LastIndexUsed());
      Tx.Commit();
    finally
      Tx.Rollback();
    end;
  finally
    Db.Close();
  end;
end;

procedure TSuzuneIndexTest.TestRebuildFailureLeavesIndexIntact();
var
  Db: TSuzuneDatabase;
  Tx: TSuzuneTransaction;
  Cat: TSuzuneCatalog;
  Col: TSuzuneCollection;
  Def: TTableDef;
  Defs: TIndexDefArray;
  IndexDef: TIndexDef;
  RootN, RootM: TPageNo;
  Caught: Boolean;
begin
  Db := TSuzuneDatabase.Create(FPath);
  try
    Tx := Db.BeginWrite();
    try
      Cat := TSuzuneCatalog.Create(Tx);
      Def := Cat.CreateCollection('badrebuild');
      Col := TSuzuneCollection.Create(Tx, Cat, Def);
      Col.InsertOne('{"_id":"d1","n":1,"m":5}');
      Col.InsertOne('{"_id":"d2","n":2,"m":5}');
      Col.InsertOne('{"_id":"d3","n":3,"m":7}');

      RootN := BuildLegacyIndexRoot(Tx,
        ['{"_id":"d1","n":1,"m":5}',
         '{"_id":"d2","n":2,"m":5}',
         '{"_id":"d3","n":3,"m":7}'],
        ['sd1', 'sd2', 'sd3'], ['n'], False);
      RootM := BuildLegacyIndexRoot(Tx,
        ['{"_id":"d1","n":1,"m":5}',
         '{"_id":"d2","n":2,"m":5}',
         '{"_id":"d3","n":3,"m":7}'],
        ['sd1', 'sd2', 'sd3'], ['m'], False);
      IndexDef := Cat.RegisterIndexDef('badrebuild', 'ok_idx', ['n'], False,
        False, RootN, IndexEncodingLegacy);
      // Def says unique over data that contains duplicate m values. A rebuild
      // must detect this and leave both old trees alone.
      IndexDef := Cat.RegisterIndexDef('badrebuild', 'u_idx', ['m'], True,
        False, RootM, IndexEncodingLegacy);
      Tx.Commit();
    finally
      Tx.Rollback();
    end;
  finally
    Db.Close();
  end;

  Db := TSuzuneDatabase.Create(FPath);
  try
    Tx := Db.BeginWrite();
    try
      Cat := TSuzuneCatalog.Create(Tx);
      AssertTrue('bad rebuild collection found',
        Cat.FindCollection('badrebuild', Def));
      Col := TSuzuneCollection.Create(Tx, Cat, Def);
      Defs := Col.IndexDefinitions();
      IndexDef := DefByName(Defs, 'ok_idx');
      AssertEquals('ok index legacy root', Int32(RootN),
        Int32(IndexDef.RootPage));
      IndexDef := DefByName(Defs, 'u_idx');
      AssertEquals('u index legacy root', Int32(RootM),
        Int32(IndexDef.RootPage));
      AssertTrue('crafted unique flag', IndexDef.Unique);

      AssertEquals('duplicate m before rebuild', Int32(2),
        Int32(Col.Count('{"m":5}')));
      AssertEquals('legacy u index used', 'u_idx', Col.LastIndexUsed());

      Caught := False;
      try
        Col.RebuildIndex('u_idx');
      except
        on E: ESuzuneDuplicateKeyError do Caught := True;
      end;
      AssertTrue('rebuild of duplicate unique rejected', Caught);
      Defs := Col.IndexDefinitions();
      IndexDef := DefByName(Defs, 'u_idx');
      AssertEquals('failed rebuild keeps u root', Int32(RootM),
        Int32(IndexDef.RootPage));
      AssertEquals('failed rebuild keeps u encoding',
        Int32(IndexEncodingLegacy), Int32(IndexDef.EncodingVersion));

      Caught := False;
      try
        Col.RebuildIndexes();
      except
        on E: ESuzuneDuplicateKeyError do Caught := True;
      end;
      AssertTrue('rebuild all of duplicate unique rejected', Caught);
      Defs := Col.IndexDefinitions();
      IndexDef := DefByName(Defs, 'ok_idx');
      AssertEquals('failed rebuild all keeps ok root', Int32(RootN),
        Int32(IndexDef.RootPage));
      AssertEquals('failed rebuild all keeps ok encoding',
        Int32(IndexEncodingLegacy), Int32(IndexDef.EncodingVersion));
      IndexDef := DefByName(Defs, 'u_idx');
      AssertEquals('failed rebuild all keeps u root', Int32(RootM),
        Int32(IndexDef.RootPage));
      AssertEquals('failed rebuild all keeps u encoding',
        Int32(IndexEncodingLegacy), Int32(IndexDef.EncodingVersion));

      AssertEquals('old index works after failure', Int32(2),
        Int32(Col.Count('{"m":5}')));
      AssertEquals('old index still used after failure', 'u_idx',
        Col.LastIndexUsed());
      AssertEquals('ok index works after failure', Int32(1),
        Int32(Col.Count('{"n":1}')));
      AssertEquals('ok index still used after failure', 'ok_idx',
        Col.LastIndexUsed());

      // Remove the duplicate, then rebuild everything.
      AssertTrue('fix duplicate value',
        Col.UpdateOne('{"_id":"d2"}', '{"$set":{"m":6}}'));
      AssertEquals('m=5 after fix', Int32(1),
        Int32(Col.Count('{"m":5}')));
      AssertEquals('m=6 after fix', Int32(1),
        Int32(Col.Count('{"m":6}')));

      AssertEquals('rebuild all after fix', Int32(2),
        Int32(Col.RebuildIndexes()));
      Defs := Col.IndexDefinitions();
      IndexDef := DefByName(Defs, 'u_idx');
      AssertEquals('u exact after rebuild', Int32(IndexEncodingExact),
        Int32(IndexDef.EncodingVersion));
      AssertTrue('u root upgraded after rebuild', IndexDef.RootPage <> RootM);
      AssertEquals('m=5 after rebuild', Int32(1),
        Int32(Col.Count('{"m":5}')));
      AssertEquals('m=6 after rebuild', Int32(1),
        Int32(Col.Count('{"m":6}')));

      Caught := False;
      try
        Col.InsertOne('{"_id":"d4","n":9,"m":5}');
      except
        on E: ESuzuneDuplicateKeyError do Caught := True;
      end;
      AssertTrue('rebuilt unique rejects duplicate', Caught);

      Tx.Commit();
    finally
      Tx.Rollback();
    end;
  finally
    Db.Close();
  end;
end;

initialization
  RegisterTest(TSuzuneIndexTest);

end.
