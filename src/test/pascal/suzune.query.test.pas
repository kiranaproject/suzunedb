unit Suzune.Query.Test;

// Tests for cursor options (sort/projection/skip/limit) and secondary indexes.

interface

uses
  SysUtils, Classes, Json.Types, Json.Reader, blaise.testing,
  Suzune.Types, Suzune.Page, Suzune.Errors, Suzune.Database, Suzune.Catalog,
  Suzune.Record, Suzune.BTree, Suzune.Collection, Suzune.Index;

type
  TSuzuneQueryTest = class(TTestCase)
  private
    FPath: string;
    FWalPath: string;
    procedure DeleteDatabaseFiles();
  protected
    procedure SetUp(); override;
    procedure TearDown(); override;
  published
    procedure TestSortProjectSkipLimit();
    procedure TestSecondaryIndexQueries();
    procedure TestIndexMaintenanceAndReopen();
    procedure TestIndexRootSurvivesSplit();
    procedure TestStringIndexOrderingAndPrefixes();
    procedure TestNumericIndexOrdering();
    procedure TestPostingListOverflowAndIndexBuild();
    procedure TestIndexedNestedPath();
    procedure TestLongIndexedStringRejected();
    procedure TestCompositeIndexes();
    procedure TestCompositeMultikeyIndex();
    procedure TestUniqueIndexes();
    procedure TestUniqueCompositeAndArrayIndexes();
    procedure TestDropIndex();
    procedure TestDropLargeIndex();
    procedure TestExistsIndexUse();
    procedure TestOrIndexPlanning();
    procedure TestRangeSeekMany();
    procedure TestSparseIndexes();
    procedure TestLargeIntegerRange();
    procedure TestNestedArrayIndexing();
    procedure TestLegacyIndexDefinitions();
    procedure TestPrimaryIdLookupFastPath();
    procedure TestEmptyFilterFastPaths();
    procedure TestUpdateDeleteSinglePassAndClone();
  end;

implementation

function DocHasField(const ADocJSON, AField: string): Boolean;
var
  Parsed: TJSONData;
begin
  Parsed := GetJSON(ADocJSON);
  Result := TJSONObject(Parsed).FindPath(AField) <> nil;
end;

function DocFieldString(const ADocJSON, AField: string): string;
var
  Parsed: TJSONData;
  Value: TJSONData;
begin
  Parsed := GetJSON(ADocJSON);
  Value := TJSONObject(Parsed).FindPath(AField);
  if Value = nil then
    Result := ''
  else
    Result := Value.AsString;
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

procedure TSuzuneQueryTest.SetUp();
begin
  FPath := GetCurrentDir() + DirectorySeparator + 'suzune_query_test_' +
    IntToStr(GetProcessID()) + '.db';
  FWalPath := FPath + '-wal';
  DeleteDatabaseFiles();
end;

procedure TSuzuneQueryTest.TearDown();
begin
  DeleteDatabaseFiles();
end;

procedure TSuzuneQueryTest.DeleteDatabaseFiles();
begin
  if FileExists(FPath) then
    DeleteFile(FPath);
  if FileExists(FWalPath) then
    DeleteFile(FWalPath);
end;

procedure TSuzuneQueryTest.TestSortProjectSkipLimit();
var
  Db: TSuzuneDatabase;
  Tx: TSuzuneTransaction;
  Cat: TSuzuneCatalog;
  Col: TSuzuneCollection;
  Def: TTableDef;
  Cursor: TSuzuneDocumentCursor;
  DocJSON: string;
  Caught: Boolean;
begin
  Db := TSuzuneDatabase.Create(FPath);
  try
    Tx := Db.BeginWrite();
    try
      Cat := TSuzuneCatalog.Create(Tx);
      Def := Cat.CreateCollection('docs');
      Col := TSuzuneCollection.Create(Tx, Cat, Def);

      Col.InsertOne('{"_id":"a","name":"Ada","age":36,"score":3.5,' +
        '"address":{"city":"London","zip":"N1"},"tags":["admin","dev"]}');
      Col.InsertOne('{"_id":"b","name":"Bob","age":25,"score":2.0,' +
        '"address":{"city":"Paris","zip":"75001"},"tags":["user"]}');
      Col.InsertOne('{"_id":"c","name":"Cy","age":40,"score":4.0,' +
        '"address":{"city":"London","zip":"E1"},"tags":["user","ops"]}');
      Col.InsertOne('{"_id":"d","name":"Dee","age":25,"score":1.5,' +
        '"address":{"city":"Berlin","zip":"10115"},"tags":["user"]}');

      Cursor := Col.Find('{}').Sort('{"age":-1,"name":1}');
      AssertEquals('sort desc age / asc name', 'c,a,b,d', IdList(Cursor));

      Cursor := Col.Find('{}').Sort('{"age":1,"name":-1}');
      AssertEquals('sort asc age / desc name', 'd,b,a,c', IdList(Cursor));

      Cursor := Col.Find('{}').Sort('{"name":1}');
      AssertEquals('sort by name', 'a,b,c,d', IdList(Cursor));

      Cursor := Col.Find('{}').Project('{"_id":1,"name":1}').
        Sort('{"age":-1,"name":1}');
      AssertEquals('projection then sort still sorts originals', 'c,a,b,d',
        IdList(Cursor));
      Cursor := Col.Find('{}').Limit(2).Sort('{"age":-1,"name":1}');
      AssertEquals('limit then sort sorts before limiting', 'c,a',
        IdList(Cursor));

      Cursor := Col.Find('{"_id":"a"}').Project('{"name":1,"age":1}');
      AssertEquals('projected count', Int32(1), Int32(Cursor.Count()));
      DocJSON := Cursor.Item(0);
      AssertTrue('include keeps _id by default', DocHasField(DocJSON, '_id'));
      AssertTrue('include keeps name', DocHasField(DocJSON, 'name'));
      AssertTrue('include keeps age', DocHasField(DocJSON, 'age'));
      AssertFalse('include drops score', DocHasField(DocJSON, 'score'));
      AssertFalse('include drops address', DocHasField(DocJSON, 'address'));
      AssertFalse('include drops tags', DocHasField(DocJSON, 'tags'));
      AssertEquals('projected name', 'Ada', DocFieldString(DocJSON, 'name'));
      AssertEquals('projected age', Int64(36), DocFieldInt(DocJSON, 'age'));

      Cursor := Col.Find('{"_id":"a"}').Project('{"_id":0,"name":1}');
      DocJSON := Cursor.Item(0);
      AssertFalse('include can drop _id', DocHasField(DocJSON, '_id'));
      AssertTrue('include keeps name without _id', DocHasField(DocJSON, 'name'));
      AssertFalse('include excludes unlisted field',
        DocHasField(DocJSON, 'age'));

      Cursor := Col.Find('{"_id":"a"}').Project('{"_id":1}');
      DocJSON := Cursor.Item(0);
      AssertTrue('_id-only projection keeps _id',
        DocHasField(DocJSON, '_id'));
      AssertFalse('_id-only projection drops name',
        DocHasField(DocJSON, 'name'));

      Cursor := Col.Find('{"_id":"a"}').Project('{"address.city":1}');
      DocJSON := Cursor.Item(0);
      AssertTrue('nested include keeps city',
        DocHasField(DocJSON, 'address.city'));
      AssertFalse('nested include omits zip',
        DocHasField(DocJSON, 'address.zip'));
      AssertTrue('nested include keeps _id', DocHasField(DocJSON, '_id'));

      Cursor := Col.Find('{"_id":"a"}').Project(
        '{"address":0,"tags":0,"_id":0}');
      DocJSON := Cursor.Item(0);
      AssertFalse('exclude removes _id', DocHasField(DocJSON, '_id'));
      AssertFalse('exclude removes address', DocHasField(DocJSON, 'address'));
      AssertFalse('exclude removes tags', DocHasField(DocJSON, 'tags'));
      AssertTrue('exclude keeps name', DocHasField(DocJSON, 'name'));
      AssertTrue('exclude keeps age', DocHasField(DocJSON, 'age'));

      Cursor := Col.Find('{"_id":"a"}').Project('{"address.zip":0}');
      DocJSON := Cursor.Item(0);
      AssertTrue('nested exclude keeps city',
        DocHasField(DocJSON, 'address.city'));
      AssertFalse('nested exclude removes zip',
        DocHasField(DocJSON, 'address.zip'));

      Cursor := Col.Find('{"_id":"a"}').Project('{"_id":0}');
      DocJSON := Cursor.Item(0);
      AssertFalse('_id-only exclusion drops _id',
        DocHasField(DocJSON, '_id'));
      AssertTrue('_id-only exclusion keeps name',
        DocHasField(DocJSON, 'name'));

      Cursor := Col.Find('{"_id":"a"}').Project('{"_id":1,"tags":0}');
      DocJSON := Cursor.Item(0);
      AssertTrue('exclude mode can keep _id', DocHasField(DocJSON, '_id'));
      AssertFalse('exclude mode drops tags', DocHasField(DocJSON, 'tags'));
      AssertTrue('exclude mode keeps name', DocHasField(DocJSON, 'name'));

      Cursor := Col.Find('{"_id":"a"}').Project('{"tags":1}');
      DocJSON := Cursor.Item(0);
      AssertTrue('array field can be included', DocHasField(DocJSON, 'tags'));
      AssertFalse('array include drops name', DocHasField(DocJSON, 'name'));

      Cursor := Col.Find('{}').Sort('{"age":-1,"name":1}').Skip(1).Limit(2);
      AssertEquals('skip/limit count', Int32(2), Int32(Cursor.Count()));
      AssertEquals('skip/limit order', 'a,b', IdList(Cursor));

      Cursor := Col.Find('{"age":{"$gte":25}}').Sort('{"age":-1,"name":1}').
        Project('{"_id":0,"name":1,"age":1}').Skip(1).Limit(2);
      AssertEquals('combined options count', Int32(2), Int32(Cursor.Count()));
      DocJSON := Cursor.Item(0);
      AssertFalse('combined projection drops _id',
        DocHasField(DocJSON, '_id'));
      AssertEquals('combined first name', 'Ada',
        DocFieldString(DocJSON, 'name'));
      AssertEquals('combined first age', Int64(36), DocFieldInt(DocJSON, 'age'));
      DocJSON := Cursor.Item(1);
      AssertEquals('combined second name', 'Bob',
        DocFieldString(DocJSON, 'name'));
      AssertEquals('combined second age', Int64(25),
        DocFieldInt(DocJSON, 'age'));

      Cursor := Col.Find('{}').Limit(0);
      AssertEquals('limit 0 means unlimited', Int32(4), Int32(Cursor.Count()));
      Cursor := Col.Find('{}').Skip(10);
      AssertEquals('skip past end', Int32(0), Int32(Cursor.Count()));

      Caught := False;
      try
        Cursor := Col.Find('{}').Project('{"name":1,"age":0}');
      except
        Caught := True;
      end;
      AssertTrue('mixed include/exclude rejected', Caught);

      Caught := False;
      try
        Cursor := Col.Find('{}').Sort('{"age":2}');
      except
        Caught := True;
      end;
      AssertTrue('invalid sort direction rejected', Caught);

      Tx.Commit();
    finally
      Tx.Rollback();
    end;
  finally
    Db.Close();
  end;
end;

procedure TSuzuneQueryTest.TestSecondaryIndexQueries();
var
  Db: TSuzuneDatabase;
  Tx: TSuzuneTransaction;
  Cat: TSuzuneCatalog;
  Col: TSuzuneCollection;
  Def: TTableDef;
  Defs: TIndexDefArray;
  Cursor: TSuzuneDocumentCursor;
  Caught: Boolean;
begin
  Db := TSuzuneDatabase.Create(FPath);
  try
    Tx := Db.BeginWrite();
    try
      Cat := TSuzuneCatalog.Create(Tx);
      Def := Cat.CreateCollection('people');
      Col := TSuzuneCollection.Create(Tx, Cat, Def);

      Col.InsertOne('{"_id":"a","name":"Ada","age":36,' +
        '"tags":["admin","dev"]}');
      Col.InsertOne('{"_id":"b","name":"Bob","age":25,"tags":["user"]}');
      Col.InsertOne('{"_id":"c","name":"Cy","age":40,"tags":["admin"]}');
      Col.InsertOne('{"_id":"d","name":"Dee","age":25,"tags":["user"]}');
      Col.InsertOne('{"_id":"e","name":"Eve","tags":["guest"]}');
      Col.InsertOne('{"_id":"f","name":"Fay","age":30,' +
        '"tags":["ops","user"]}');

      Col.CreateIndex('age_idx', 'age');
      Defs := Col.IndexDefinitions();
      AssertEquals('one index definition', Int32(1), Int32(Length(Defs)));
      AssertEquals('index name', 'age_idx', Defs[0].Name);
      AssertEquals('index field', 'age', Defs[0].Fields[0]);
      AssertFalse('plain index is not sparse', Defs[0].Sparse);

      AssertEquals('indexed equality', Int32(2),
        Int32(Col.Count('{"age":25}')));
      AssertEquals('equality uses index', 'age_idx', Col.LastIndexUsed());

      AssertEquals('indexed $gte', Int32(3),
        Int32(Col.Count('{"age":{"$gte":30}}')));
      AssertEquals('$gte uses index', 'age_idx', Col.LastIndexUsed());

      AssertEquals('indexed $gt', Int32(3),
        Int32(Col.Count('{"age":{"$gt":25}}')));
      AssertEquals('indexed $lt', Int32(2),
        Int32(Col.Count('{"age":{"$lt":30}}')));
      AssertEquals('indexed $lte', Int32(2),
        Int32(Col.Count('{"age":{"$lte":25}}')));
      AssertEquals('indexed combined range', Int32(2),
        Int32(Col.Count('{"age":{"$gt":25,"$lt":37}}')));
      AssertEquals('combined range uses index', 'age_idx',
        Col.LastIndexUsed());

      AssertEquals('indexed $in', Int32(3),
        Int32(Col.Count('{"age":{"$in":[25,40]}}')));
      AssertEquals('$in uses index', 'age_idx', Col.LastIndexUsed());
      AssertEquals('indexed $eq', Int32(1),
        Int32(Col.Count('{"age":{"$eq":36}}')));

      AssertEquals('non-indexed field', Int32(1),
        Int32(Col.Count('{"name":"Ada"}')));
      AssertEquals('non-indexed query scans', '', Col.LastIndexUsed());

      AssertEquals('$or falls back to scan', Int32(3),
        Int32(Col.Count('{"$or":[{"age":25},{"name":"Cy"}]}')));
      AssertEquals('$or did not use index', '', Col.LastIndexUsed());

      AssertEquals('$exists false', Int32(1),
        Int32(Col.Count('{"age":{"$exists":false}}')));
      AssertEquals('$exists false uses index', 'age_idx',
        Col.LastIndexUsed());

      AssertEquals('$and can use index', Int32(2),
        Int32(Col.Count('{"$and":[{"age":{"$gte":30}},' +
        '{"tags":"admin"}]}')));
      AssertEquals('$and used index', 'age_idx', Col.LastIndexUsed());

      Cursor := Col.Find('{"age":{"$gte":30}}').Sort('{"age":1}').
        Project('{"_id":1,"name":1,"age":1}');
      AssertEquals('indexed cursor count', Int32(3), Int32(Cursor.Count()));
      AssertEquals('indexed cursor order', 'f,a,c', IdList(Cursor));

      Caught := False;
      try
        Col.CreateIndex('age_idx', 'age');
      except
        Caught := True;
      end;
      AssertTrue('duplicate index name rejected', Caught);

      Tx.Commit();
    finally
      Tx.Rollback();
    end;
  finally
    Db.Close();
  end;
end;

procedure TSuzuneQueryTest.TestIndexMaintenanceAndReopen();
var
  Db: TSuzuneDatabase;
  Tx: TSuzuneTransaction;
  Cat: TSuzuneCatalog;
  Col: TSuzuneCollection;
  Def: TTableDef;
  Defs: TIndexDefArray;
begin
  Db := TSuzuneDatabase.Create(FPath);
  try
    Tx := Db.BeginWrite();
    try
      Cat := TSuzuneCatalog.Create(Tx);
      Def := Cat.CreateCollection('people');
      Col := TSuzuneCollection.Create(Tx, Cat, Def);
      Col.CreateIndex('age_idx', 'age');
      Col.CreateIndex('tags_idx', 'tags');

      Col.InsertOne('{"_id":"a","name":"Ada","age":36,' +
        '"tags":["admin","dev"]}');
      Col.InsertOne('{"_id":"b","name":"Bob","age":25,"tags":["user"]}');
      Col.InsertOne('{"_id":"c","name":"Cy","age":40,"tags":["admin"]}');
      Col.InsertOne('{"_id":"d","name":"Dee","age":25,"tags":["user"]}');
      Col.InsertOne('{"_id":"e","name":"Eve","tags":["guest"]}');
      Col.InsertOne('{"_id":"f","name":"Fay","age":30,' +
        '"tags":["ops","user"]}');

      AssertEquals('initial age 25', Int32(2),
        Int32(Col.Count('{"age":25}')));
      AssertEquals('initial tags admin', Int32(2),
        Int32(Col.Count('{"tags":"admin"}')));
      AssertEquals('array field range', Int32(4),
        Int32(Col.Count('{"tags":{"$gt":"dev"}}')));
      AssertEquals('array range uses index', 'tags_idx',
        Col.LastIndexUsed());
      AssertEquals('array field $lt', Int32(2),
        Int32(Col.Count('{"tags":{"$lt":"dev"}}')));

      AssertTrue('update Bob age', Col.UpdateOne('{"_id":"b"}',
        '{"$set":{"age":50}}'));
      AssertEquals('old age removed from index', Int32(1),
        Int32(Col.Count('{"age":25}')));
      AssertEquals('new age added to index', Int32(1),
        Int32(Col.Count('{"age":50}')));
      AssertEquals('age index still used after update', 'age_idx',
        Col.LastIndexUsed());

      AssertEquals('update many users', Int32(3),
        Int32(Col.UpdateMany('{"tags":"user"}', '{"$inc":{"age":1}}')));
      AssertEquals('Bob age 51 indexed', Int32(1),
        Int32(Col.Count('{"age":51}')));
      AssertEquals('Dee age 26 indexed', Int32(1),
        Int32(Col.Count('{"age":26}')));
      AssertEquals('Fay age 31 indexed', Int32(1),
        Int32(Col.Count('{"age":31}')));

      AssertTrue('push admin tag on Fay', Col.UpdateOne('{"_id":"f"}',
        '{"$push":{"tags":"admin"}}'));
      AssertEquals('array index updated on push', Int32(3),
        Int32(Col.Count('{"tags":"admin"}')));
      AssertEquals('tags index used after push', 'tags_idx',
        Col.LastIndexUsed());

      AssertTrue('replace Ada tags', Col.UpdateOne('{"_id":"a"}',
        '{"$set":{"tags":["user"]}}'));
      AssertEquals('old array elements removed', Int32(0),
        Int32(Col.Count('{"tags":"dev"}')));
      AssertEquals('new array elements added', Int32(4),
        Int32(Col.Count('{"tags":"user"}')));
      AssertEquals('remaining admin tags', Int32(2),
        Int32(Col.Count('{"tags":"admin"}')));

      AssertTrue('delete Cy', Col.DeleteOne('{"_id":"c"}'));
      AssertEquals('deleted age gone from index', Int32(0),
        Int32(Col.Count('{"age":40}')));
      AssertEquals('deleted tag gone from index', Int32(1),
        Int32(Col.Count('{"tags":"admin"}')));

      AssertEquals('delete many by indexed range', Int32(1),
        Int32(Col.DeleteMany('{"age":{"$gte":50}}')));
      AssertEquals('remaining documents', Int32(4),
        Int32(Col.Count('{}')));

      Tx.Commit();
      AssertTrue('checkpoint after indexed writes', Db.Checkpoint());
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
      AssertTrue('collection survives reopen',
        Cat.FindCollection('people', Def));
      Col := TSuzuneCollection.Create(Tx, Cat, Def);
      Defs := Col.IndexDefinitions();
      AssertEquals('indexes survive reopen', Int32(2), Int32(Length(Defs)));
      AssertEquals('count after reopen', Int32(4), Int32(Col.Count('{}')));

      AssertEquals('indexed age after reopen', Int32(1),
        Int32(Col.Count('{"age":26}')));
      AssertEquals('age index loaded after reopen', 'age_idx',
        Col.LastIndexUsed());
      AssertEquals('indexed tag after reopen', Int32(1),
        Int32(Col.Count('{"tags":"admin"}')));
      AssertEquals('tags index loaded after reopen', 'tags_idx',
        Col.LastIndexUsed());
      Tx.Commit();
    finally
      Tx.Rollback();
    end;
  finally
    Db.Close();
  end;
end;

procedure TSuzuneQueryTest.TestIndexRootSurvivesSplit();
const
  DocCount = 400;
var
  Db: TSuzuneDatabase;
  Tx: TSuzuneTransaction;
  Cat: TSuzuneCatalog;
  Col: TSuzuneCollection;
  Def: TTableDef;
  IndexDef: TIndexDef;
  Defs: TIndexDefArray;
  InitialRoot, FinalRoot, ReopenedRoot: TPageNo;
  I: Int;
  Pad: string;
begin
  Pad := '';
  for I := 0 to 99 do
    Pad := Pad + 'y';

  Db := TSuzuneDatabase.Create(FPath);
  try
    Tx := Db.BeginWrite();
    try
      Cat := TSuzuneCatalog.Create(Tx);
      Def := Cat.CreateCollection('bigindex');
      Col := TSuzuneCollection.Create(Tx, Cat, Def);
      IndexDef := Col.CreateIndex('n_idx', 'n');
      InitialRoot := IndexDef.RootPage;

      for I := 1 to DocCount do
        Col.InsertOne('{"_id":"id' + IntToStr(I) + '","n":' + IntToStr(I) +
          ',"m":' + IntToStr(I) + ',"payload":"' + Pad + '"}');

      // This index is built from existing documents, exercising the
      // population path (including root splits) rather than insert upkeep.
      IndexDef := Col.CreateIndex('m_idx', 'm');
      Defs := Col.IndexDefinitions();
      FinalRoot := 0;
      for I := 0 to High(Defs) do
        if Defs[I].Name = 'n_idx' then
          FinalRoot := Defs[I].RootPage;
      AssertTrue('index root changed after splits', FinalRoot <> InitialRoot);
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
      AssertTrue('indexed collection survives reopen',
        Cat.FindCollection('bigindex', Def));
      Col := TSuzuneCollection.Create(Tx, Cat, Def);
      Defs := Col.IndexDefinitions();
      AssertEquals('both indexes survive reopen', Int32(2),
        Int32(Length(Defs)));
      ReopenedRoot := 0;
      for I := 0 to High(Defs) do
        if Defs[I].Name = 'n_idx' then
          ReopenedRoot := Defs[I].RootPage;
      AssertEquals('split index root persisted', Int32(FinalRoot),
        Int32(ReopenedRoot));
      AssertEquals('all documents survive', Int32(DocCount),
        Int32(Col.Count('{}')));
      AssertEquals('indexed range after reopen', Int32(201),
        Int32(Col.Count('{"n":{"$gte":200}}')));
      AssertEquals('range used index', 'n_idx', Col.LastIndexUsed());
      AssertEquals('indexed equality after reopen', Int32(1),
        Int32(Col.Count('{"n":250}')));
      AssertEquals('late-built index equality after reopen', Int32(1),
        Int32(Col.Count('{"m":250}')));
      AssertEquals('late index used', 'm_idx', Col.LastIndexUsed());
      AssertEquals('late-built index range after reopen', Int32(201),
        Int32(Col.Count('{"m":{"$gte":200}}')));
      Tx.Commit();
    finally
      Tx.Rollback();
    end;
  finally
    Db.Close();
  end;
end;

procedure TSuzuneQueryTest.TestStringIndexOrderingAndPrefixes();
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
      Def := Cat.CreateCollection('strings');
      Col := TSuzuneCollection.Create(Tx, Cat, Def);

      // Lexicographic order: "", "a", "a\0b", "ab", "abc", "b".
      Col.InsertOne('{"_id":"s1","name":""}');
      Col.InsertOne('{"_id":"s2","name":"a"}');
      Col.InsertOne('{"_id":"s3","name":"ab"}');
      Col.InsertOne('{"_id":"s4","name":"abc"}');
      Col.InsertOne('{"_id":"s5","name":"b"}');
      Col.InsertOne('{"_id":"s6","name":"a\u0000b"}');
      Col.CreateIndex('name_idx', 'name');

      AssertEquals('empty string equality', Int32(1),
        Int32(Col.Count('{"name":""}')));
      AssertEquals('empty string uses index', 'name_idx',
        Col.LastIndexUsed());

      AssertEquals('prefix string equality', Int32(1),
        Int32(Col.Count('{"name":"a"}')));
      AssertEquals('"ab" does not match "abc"', Int32(1),
        Int32(Col.Count('{"name":"ab"}')));
      AssertEquals('escaped NUL equality', Int32(1),
        Int32(Col.Count('{"name":"a\u0000b"}')));

      AssertEquals('string $gt', Int32(4),
        Int32(Col.Count('{"name":{"$gt":"a"}}')));
      AssertEquals('string $gte', Int32(3),
        Int32(Col.Count('{"name":{"$gte":"ab"}}')));
      AssertEquals('string $lt', Int32(3),
        Int32(Col.Count('{"name":{"$lt":"ab"}}')));
      AssertEquals('string $lte', Int32(4),
        Int32(Col.Count('{"name":{"$lte":"ab"}}')));
      AssertEquals('string combined range', Int32(3),
        Int32(Col.Count('{"name":{"$gt":"a","$lt":"b"}}')));
      AssertEquals('string $in', Int32(2),
        Int32(Col.Count('{"name":{"$in":["ab","b"]}}')));
      AssertEquals('string index used for range', 'name_idx',
        Col.LastIndexUsed());

      Cursor := Col.Find('{}').Sort('{"name":1}');
      AssertEquals('string sort order', 's1,s2,s6,s3,s4,s5',
        IdList(Cursor));

      Tx.Commit();
    finally
      Tx.Rollback();
    end;
  finally
    Db.Close();
  end;
end;

procedure TSuzuneQueryTest.TestNumericIndexOrdering();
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
      Def := Cat.CreateCollection('numbers');
      Col := TSuzuneCollection.Create(Tx, Cat, Def);

      Col.InsertOne('{"_id":"n1","v":-10}');
      Col.InsertOne('{"_id":"n2","v":-2.5}');
      Col.InsertOne('{"_id":"n3","v":0}');
      Col.InsertOne('{"_id":"n4","v":2.5}');
      Col.InsertOne('{"_id":"n5","v":3.5}');
      Col.InsertOne('{"_id":"n6","v":10}');
      Col.CreateIndex('v_idx', 'v');

      AssertEquals('negative range $gt', Int32(5),
        Int32(Col.Count('{"v":{"$gt":-5}}')));
      AssertEquals('negative range uses index', 'v_idx',
        Col.LastIndexUsed());
      AssertEquals('negative range $gte', Int32(5),
        Int32(Col.Count('{"v":{"$gte":-2.5}}')));
      AssertEquals('negative range $lt', Int32(2),
        Int32(Col.Count('{"v":{"$lt":0}}')));
      AssertEquals('cross-zero range $lte', Int32(4),
        Int32(Col.Count('{"v":{"$lte":2.5}}')));
      AssertEquals('combined negative range', Int32(4),
        Int32(Col.Count('{"v":{"$gt":-5,"$lt":5}}')));
      AssertEquals('float equality', Int32(1),
        Int32(Col.Count('{"v":0.0}')));
      AssertEquals('numeric $in', Int32(2),
        Int32(Col.Count('{"v":{"$in":[-10,3.5]}}')));
      AssertEquals('numeric index still used', 'v_idx', Col.LastIndexUsed());

      Cursor := Col.Find('{}').Sort('{"v":1}');
      AssertEquals('numeric sort ascending', 'n1,n2,n3,n4,n5,n6',
        IdList(Cursor));
      Cursor := Col.Find('{}').Sort('{"v":-1}');
      AssertEquals('numeric sort descending', 'n6,n5,n4,n3,n2,n1',
        IdList(Cursor));

      Tx.Commit();
    finally
      Tx.Rollback();
    end;
  finally
    Db.Close();
  end;
end;

procedure TSuzuneQueryTest.TestPostingListOverflowAndIndexBuild();
const
  DocCount = 200;
var
  Db: TSuzuneDatabase;
  Tx: TSuzuneTransaction;
  Cat: TSuzuneCatalog;
  Col: TSuzuneCollection;
  Def: TTableDef;
  I: Int;
begin
  Db := TSuzuneDatabase.Create(FPath);
  try
    Tx := Db.BeginWrite();
    try
      Cat := TSuzuneCatalog.Create(Tx);
      Def := Cat.CreateCollection('postings');
      Col := TSuzuneCollection.Create(Tx, Cat, Def);

      for I := 1 to DocCount do
        Col.InsertOne('{"_id":"d' + IntToStr(I) + '","tag":"common","n":' +
          IntToStr(I) + '}');

      // Build the index from existing documents. The posting list for
      // "common" is much larger than one page's inline value limit.
      Col.CreateIndex('tag_idx', 'tag');
      AssertEquals('built index covers existing docs', Int32(DocCount),
        Int32(Col.Count('{"tag":"common"}')));
      AssertEquals('built index is used', 'tag_idx', Col.LastIndexUsed());

      Col.InsertOne('{"_id":"d201","tag":"common","n":201}');
      AssertEquals('posting list updated after insert', Int32(201),
        Int32(Col.Count('{"tag":"common"}')));

      AssertEquals('delete by non-indexed field', Int32(100),
        Int32(Col.DeleteMany('{"n":{"$lte":100}}')));
      AssertEquals('posting list after deletes', Int32(101),
        Int32(Col.Count('{"tag":"common"}')));

      AssertTrue('move one document to a new tag',
        Col.UpdateOne('{"_id":"d201"}', '{"$set":{"tag":"rare"}}'));
      AssertEquals('common after move', Int32(100),
        Int32(Col.Count('{"tag":"common"}')));
      AssertEquals('rare after move', Int32(1),
        Int32(Col.Count('{"tag":"rare"}')));
      AssertEquals('rare query used index', 'tag_idx', Col.LastIndexUsed());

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
      AssertTrue('posting collection survives reopen',
        Cat.FindCollection('postings', Def));
      Col := TSuzuneCollection.Create(Tx, Cat, Def);
      AssertEquals('common posting after reopen', Int32(100),
        Int32(Col.Count('{"tag":"common"}')));
      AssertEquals('rare posting after reopen', Int32(1),
        Int32(Col.Count('{"tag":"rare"}')));
      AssertEquals('index still used after reopen', 'tag_idx',
        Col.LastIndexUsed());
      Tx.Commit();
    finally
      Tx.Rollback();
    end;
  finally
    Db.Close();
  end;
end;

procedure TSuzuneQueryTest.TestIndexedNestedPath();
var
  Db: TSuzuneDatabase;
  Tx: TSuzuneTransaction;
  Cat: TSuzuneCatalog;
  Col: TSuzuneCollection;
  Def: TTableDef;
begin
  Db := TSuzuneDatabase.Create(FPath);
  try
    Tx := Db.BeginWrite();
    try
      Cat := TSuzuneCatalog.Create(Tx);
      Def := Cat.CreateCollection('nested');
      Col := TSuzuneCollection.Create(Tx, Cat, Def);
      Col.CreateIndex('city_idx', 'address.city');

      Col.InsertOne('{"_id":"n1","address":{"city":"London"}}');
      Col.InsertOne('{"_id":"n2","address":{"city":"Paris"}}');
      Col.InsertOne('{"_id":"n3","address":{"city":"London"}}');
      Col.InsertOne('{"_id":"n4","name":"No address"}');

      AssertEquals('nested equality uses index', Int32(2),
        Int32(Col.Count('{"address.city":"London"}')));
      AssertEquals('nested index name', 'city_idx', Col.LastIndexUsed());
      AssertEquals('nested $in uses index', Int32(3),
        Int32(Col.Count('{"address.city":{"$in":["London","Paris"]}}')));

      AssertTrue('move nested field', Col.UpdateOne('{"_id":"n1"}',
        '{"$set":{"address.city":"Paris"}}'));
      AssertEquals('nested old value removed', Int32(1),
        Int32(Col.Count('{"address.city":"London"}')));
      AssertEquals('nested new value added', Int32(2),
        Int32(Col.Count('{"address.city":"Paris"}')));
      AssertEquals('nested index still used', 'city_idx',
        Col.LastIndexUsed());

      AssertTrue('delete nested indexed doc', Col.DeleteOne('{"_id":"n2"}'));
      AssertEquals('nested delete updated index', Int32(1),
        Int32(Col.Count('{"address.city":"Paris"}')));
      AssertEquals('nested delete used index', 'city_idx',
        Col.LastIndexUsed());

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
      AssertTrue('nested collection survives reopen',
        Cat.FindCollection('nested', Def));
      Col := TSuzuneCollection.Create(Tx, Cat, Def);
      AssertEquals('nested index survives reopen', Int32(1),
        Int32(Col.Count('{"address.city":"Paris"}')));
      AssertEquals('nested index loaded after reopen', 'city_idx',
        Col.LastIndexUsed());
      Tx.Commit();
    finally
      Tx.Rollback();
    end;
  finally
    Db.Close();
  end;
end;

procedure TSuzuneQueryTest.TestLongIndexedStringRejected();
var
  Db: TSuzuneDatabase;
  Tx: TSuzuneTransaction;
  Cat: TSuzuneCatalog;
  Col: TSuzuneCollection;
  Def: TTableDef;
  I: Int;
  LongStr: string;
  Caught: Boolean;
begin
  Db := TSuzuneDatabase.Create(FPath);
  try
    Tx := Db.BeginWrite();
    try
      Cat := TSuzuneCatalog.Create(Tx);
      Def := Cat.CreateCollection('longdocs');
      Col := TSuzuneCollection.Create(Tx, Cat, Def);
      Col.CreateIndex('text_idx', 'text');
      Tx.Commit();
    finally
      Tx.Rollback();
    end;

    LongStr := '';
    for I := 1 to 1100 do
      LongStr := LongStr + 'x';

    Tx := Db.BeginWrite();
    try
      Cat := TSuzuneCatalog.Create(Tx);
      AssertTrue('long-string collection exists',
        Cat.FindCollection('longdocs', Def));
      Col := TSuzuneCollection.Create(Tx, Cat, Def);
      Caught := False;
      try
        Col.InsertOne('{"_id":"long","text":"' + LongStr + '"}');
      except
        Caught := True;
      end;
      AssertTrue('overlong indexed string rejected', Caught);
    finally
      Tx.Rollback();
    end;

    Tx := Db.BeginRead();
    try
      Cat := TSuzuneCatalog.Create(Tx);
      AssertTrue('long-string collection still exists',
        Cat.FindCollection('longdocs', Def));
      Col := TSuzuneCollection.Create(Tx, Cat, Def);
      AssertEquals('failed insert rolled back', Int32(0),
        Int32(Col.Count('{}')));
      Tx.Commit();
    finally
      Tx.Rollback();
    end;
  finally
    Db.Close();
  end;
end;

procedure TSuzuneQueryTest.TestCompositeIndexes();
var
  Db: TSuzuneDatabase;
  Tx: TSuzuneTransaction;
  Cat: TSuzuneCatalog;
  Col: TSuzuneCollection;
  Def: TTableDef;
  Defs: TIndexDefArray;
  IndexDef: TIndexDef;
  Cursor: TSuzuneDocumentCursor;
begin
  Db := TSuzuneDatabase.Create(FPath);
  try
    Tx := Db.BeginWrite();
    try
      Cat := TSuzuneCatalog.Create(Tx);
      Def := Cat.CreateCollection('people2');
      Col := TSuzuneCollection.Create(Tx, Cat, Def);

      Col.InsertOne('{"_id":"c1","first":"Ada","last":"Lovelace","age":36}');
      Col.InsertOne('{"_id":"c2","first":"Ada","last":"Byron","age":36}');
      Col.InsertOne('{"_id":"c3","first":"Bob","last":"Smith","age":25}');
      Col.InsertOne('{"_id":"c4","first":"Bob","last":"Jones","age":40}');
      Col.InsertOne('{"_id":"c5","first":"Cy","age":50}');
      Col.InsertOne('{"_id":"c6","first":"Ada","last":"Lovelace","age":30}');
      Col.InsertOne('{"_id":"c7","first":"Dee","last":"X","age":20}');

      IndexDef := Col.CreateCompositeIndex('name_idx', ['first', 'last']);
      AssertEquals('composite field count', Int32(2),
        Int32(Length(IndexDef.Fields)));
      AssertEquals('composite field 0', 'first', IndexDef.Fields[0]);
      AssertEquals('composite field 1', 'last', IndexDef.Fields[1]);
      AssertFalse('composite index is not unique', IndexDef.Unique);
      AssertFalse('composite index is not sparse', IndexDef.Sparse);

      AssertEquals('exact composite equality', Int32(2),
        Int32(Col.Count('{"first":"Ada","last":"Lovelace"}')));
      AssertEquals('exact used composite', 'name_idx', Col.LastIndexUsed());

      AssertEquals('prefix equality', Int32(3),
        Int32(Col.Count('{"first":"Ada"}')));
      AssertEquals('prefix used composite', 'name_idx', Col.LastIndexUsed());

      AssertEquals('prefix includes missing later field', Int32(1),
        Int32(Col.Count('{"first":"Cy"}')));
      AssertEquals('missing later field used composite', 'name_idx',
        Col.LastIndexUsed());

      AssertEquals('prefix plus last range', Int32(2),
        Int32(Col.Count('{"first":"Ada","last":{"$gt":"Byron"}}')));
      AssertEquals('prefix range used composite', 'name_idx',
        Col.LastIndexUsed());

      AssertEquals('prefix plus last in', Int32(3),
        Int32(Col.Count('{"first":"Ada","last":{"$in":["Byron","Lovelace"]}}')));
      AssertEquals('prefix in used composite', 'name_idx',
        Col.LastIndexUsed());

      AssertEquals('$in prior field plus last equality', Int32(1),
        Int32(Col.Count('{"first":{"$in":["Ada","Bob"]},"last":"Byron"}')));
      AssertEquals('$in prior field used composite', 'name_idx',
        Col.LastIndexUsed());

      AssertEquals('missing last field in range', Int32(0),
        Int32(Col.Count('{"first":"Cy","last":{"$gt":"A"}}')));

      AssertEquals('first-field range falls back', Int32(4),
        Int32(Col.Count('{"first":{"$gte":"Bob"}}')));
      AssertEquals('first-field range did not use composite', '',
        Col.LastIndexUsed());

      AssertEquals('$and composite equality', Int32(1),
        Int32(Col.Count('{"$and":[{"first":"Bob"},{"last":"Smith"}]}')));
      AssertEquals('$and used composite', 'name_idx', Col.LastIndexUsed());

      Cursor := Col.Find('{"first":"Ada"}').Sort('{"last":1}').
        Project('{"_id":1,"last":1}');
      AssertEquals('composite cursor count', Int32(3),
        Int32(Cursor.Count()));
      AssertEquals('composite cursor sorted', 'c2,c1,c6', IdList(Cursor));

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
      AssertTrue('composite collection survives reopen',
        Cat.FindCollection('people2', Def));
      Col := TSuzuneCollection.Create(Tx, Cat, Def);
      Defs := Col.IndexDefinitions();
      AssertEquals('composite index survives reopen', Int32(1),
        Int32(Length(Defs)));
      AssertEquals('composite field count survives reopen', Int32(2),
        Int32(Length(Defs[0].Fields)));
      AssertFalse('composite index still not unique', Defs[0].Unique);
      AssertFalse('composite index still not sparse', Defs[0].Sparse);
      AssertEquals('composite exact after reopen', Int32(2),
        Int32(Col.Count('{"first":"Ada","last":"Lovelace"}')));
      AssertEquals('composite index used after reopen', 'name_idx',
        Col.LastIndexUsed());
      Tx.Commit();
    finally
      Tx.Rollback();
    end;
  finally
    Db.Close();
  end;
end;

procedure TSuzuneQueryTest.TestCompositeMultikeyIndex();
var
  Db: TSuzuneDatabase;
  Tx: TSuzuneTransaction;
  Cat: TSuzuneCatalog;
  Col: TSuzuneCollection;
  Def: TTableDef;
begin
  Db := TSuzuneDatabase.Create(FPath);
  try
    Tx := Db.BeginWrite();
    try
      Cat := TSuzuneCatalog.Create(Tx);
      Def := Cat.CreateCollection('multikey');
      Col := TSuzuneCollection.Create(Tx, Cat, Def);

      Col.InsertOne('{"_id":"m1","tags":["admin","dev"],"age":36}');
      Col.InsertOne('{"_id":"m2","tags":["admin"],"age":25}');
      Col.InsertOne('{"_id":"m3","tags":["user"],"age":40}');
      Col.InsertOne('{"_id":"m4","age":50}');
      Col.InsertOne('{"_id":"m5","tags":[],"age":20}');
      Col.InsertOne('{"_id":"m6","tags":["admin"]}');

      Col.CreateCompositeIndex('ta_idx', ['tags', 'age']);

      AssertEquals('multikey composite exact and range', Int32(1),
        Int32(Col.Count('{"tags":"admin","age":{"$gte":30}}')));
      AssertEquals('multikey composite used', 'ta_idx',
        Col.LastIndexUsed());

      AssertEquals('multikey prefix', Int32(3),
        Int32(Col.Count('{"tags":"admin"}')));
      AssertEquals('multikey prefix used', 'ta_idx', Col.LastIndexUsed());

      AssertEquals('multikey $in and range', Int32(3),
        Int32(Col.Count('{"tags":{"$in":["admin","user"]},' +
        '"age":{"$lt":41}}')));
      AssertEquals('multikey $in used', 'ta_idx', Col.LastIndexUsed());

      AssertEquals('multikey no match', Int32(0),
        Int32(Col.Count('{"tags":"nope"}')));

      AssertEquals('multikey missing trailing field not in lte', Int32(1),
        Int32(Col.Count('{"tags":"admin","age":{"$lte":25}}')));

      AssertEquals('age only falls back', Int32(3),
        Int32(Col.Count('{"age":{"$gte":30}}')));
      AssertEquals('age only did not use composite', '',
        Col.LastIndexUsed());

      Tx.Commit();
    finally
      Tx.Rollback();
    end;
  finally
    Db.Close();
  end;
end;

procedure TSuzuneQueryTest.TestUniqueIndexes();
var
  Db: TSuzuneDatabase;
  Tx: TSuzuneTransaction;
  Cat: TSuzuneCatalog;
  Col: TSuzuneCollection;
  Def: TTableDef;
  Defs: TIndexDefArray;
  Caught: Boolean;
begin
  Db := TSuzuneDatabase.Create(FPath);
  try
    Tx := Db.BeginWrite();
    try
      Cat := TSuzuneCatalog.Create(Tx);
      Def := Cat.CreateCollection('users_u');
      Col := TSuzuneCollection.Create(Tx, Cat, Def);
      Col.CreateUniqueIndex('email_u', 'email');
      Col.CreateUniqueIndex('n_u', 'n');

      Col.InsertOne('{"_id":"u1","email":"a@x","n":1}');
      Col.InsertOne('{"_id":"u2","email":"b@x","n":2}');
      Col.InsertOne('{"_id":"u3","email":"c@x","n":3}');
      AssertEquals('unique collection count', Int32(3),
        Int32(Col.Count('{}')));

      Caught := False;
      try
        Col.InsertOne('{"_id":"u4","email":"a@x","n":4}');
      except
        on E: ESuzuneDuplicateKeyError do Caught := True;
      end;
      AssertTrue('duplicate email rejected', Caught);
      AssertEquals('failed insert left count', Int32(3),
        Int32(Col.Count('{}')));

      Caught := False;
      try
        Col.InsertOne('{"_id":"u5","email":"e@x","n":1}');
      except
        on E: ESuzuneDuplicateKeyError do Caught := True;
      end;
      AssertTrue('duplicate n rejected', Caught);

      Caught := False;
      try
        Col.UpdateOne('{"_id":"u2"}', '{"$set":{"email":"a@x"}}');
      except
        on E: ESuzuneDuplicateKeyError do Caught := True;
      end;
      AssertTrue('update to duplicate email rejected', Caught);
      AssertEquals('failed update left doc unchanged', Int32(1),
        Int32(Col.Count('{"_id":"u2","email":"b@x"}')));

      AssertTrue('update to new unique email',
        Col.UpdateOne('{"_id":"u2"}', '{"$set":{"email":"b2@x"}}'));
      AssertEquals('new email indexed', Int32(1),
        Int32(Col.Count('{"email":"b2@x"}')));
      AssertEquals('old email removed', Int32(0),
        Int32(Col.Count('{"email":"b@x"}')));

      // Missing unique values are indexed as null.
      Col.InsertOne('{"_id":"u6","email":"f@x"}');
      Caught := False;
      try
        Col.InsertOne('{"_id":"u7","email":"g@x"}');
      except
        on E: ESuzuneDuplicateKeyError do Caught := True;
      end;
      AssertTrue('second missing unique value rejected', Caught);
      AssertEquals('count after missing insert', Int32(4),
        Int32(Col.Count('{}')));

      // A batch can shift unique values through each other.
      AssertEquals('shift unique numbers', Int32(3),
        Int32(Col.UpdateMany('{"n":{"$gte":1}}', '{"$inc":{"n":1}}')));
      AssertEquals('n 2 after shift', Int32(1),
        Int32(Col.Count('{"n":2}')));
      AssertEquals('n 4 after shift', Int32(1),
        Int32(Col.Count('{"n":4}')));

      // A batch that ends with duplicate values is rejected up front.
      Caught := False;
      try
        Col.UpdateMany('{"n":{"$gte":2}}', '{"$set":{"n":2}}');
      except
        on E: ESuzuneDuplicateKeyError do Caught := True;
      end;
      AssertTrue('batch duplicate rejected', Caught);
      AssertEquals('batch rejection left n 2', Int32(1),
        Int32(Col.Count('{"n":2}')));
      AssertEquals('batch rejection left n 3', Int32(1),
        Int32(Col.Count('{"n":3}')));
      AssertEquals('batch rejection left n 4', Int32(1),
        Int32(Col.Count('{"n":4}')));

      AssertTrue('delete owner of unique values',
        Col.DeleteOne('{"_id":"u1"}'));
      Col.InsertOne('{"_id":"u9","email":"a@x","n":2}');
      AssertEquals('unique values reusable after delete', Int32(4),
        Int32(Col.Count('{}')));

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
      AssertTrue('unique collection survives reopen',
        Cat.FindCollection('users_u', Def));
      Col := TSuzuneCollection.Create(Tx, Cat, Def);
      Defs := Col.IndexDefinitions();
      AssertEquals('unique indexes survive reopen', Int32(2),
        Int32(Length(Defs)));
      AssertTrue('unique flags survive reopen',
        Defs[0].Unique and Defs[1].Unique);

      Caught := False;
      try
        Col.InsertOne('{"_id":"u8","email":"a@x","n":5}');
      except
        on E: ESuzuneDuplicateKeyError do Caught := True;
      end;
      AssertTrue('unique constraint survives reopen', Caught);
      AssertEquals('reopen count unchanged', Int32(4),
        Int32(Col.Count('{}')));

      AssertTrue('drop unique email index', Col.DropIndex('email_u'));
      Col.InsertOne('{"_id":"u8","email":"a@x","n":5}');
      AssertEquals('duplicate email allowed after unique drop', Int32(5),
        Int32(Col.Count('{}')));
      Tx.Commit();
    finally
      Tx.Rollback();
    end;
  finally
    Db.Close();
  end;
end;

procedure TSuzuneQueryTest.TestUniqueCompositeAndArrayIndexes();
var
  Db: TSuzuneDatabase;
  Tx: TSuzuneTransaction;
  Cat: TSuzuneCatalog;
  Col: TSuzuneCollection;
  Def: TTableDef;
  Defs: TIndexDefArray;
  IndexDef: TIndexDef;
  Caught: Boolean;
begin
  Db := TSuzuneDatabase.Create(FPath);
  try
    Tx := Db.BeginWrite();
    try
      Cat := TSuzuneCatalog.Create(Tx);

      Def := Cat.CreateCollection('pairs');
      Col := TSuzuneCollection.Create(Tx, Cat, Def);
      IndexDef := Col.CreateCompositeIndex('pair_u', ['a', 'b'], [ioUnique]);
      AssertTrue('composite unique flag', IndexDef.Unique);
      Col.InsertOne('{"_id":"p1","a":1,"b":1}');
      Col.InsertOne('{"_id":"p2","a":1,"b":2}');
      Col.InsertOne('{"_id":"p3","a":2,"b":1}');
      Caught := False;
      try
        Col.InsertOne('{"_id":"p4","a":1,"b":2}');
      except
        on E: ESuzuneDuplicateKeyError do Caught := True;
      end;
      AssertTrue('duplicate composite pair rejected', Caught);

      Col.InsertOne('{"_id":"p5","a":1}');
      Caught := False;
      try
        Col.InsertOne('{"_id":"p6","a":1}');
      except
        on E: ESuzuneDuplicateKeyError do Caught := True;
      end;
      AssertTrue('second missing composite value rejected', Caught);

      Caught := False;
      try
        Col.UpdateOne('{"_id":"p3"}', '{"$set":{"a":1,"b":2}}');
      except
        on E: ESuzuneDuplicateKeyError do Caught := True;
      end;
      AssertTrue('update to duplicate composite rejected', Caught);
      AssertEquals('failed composite update left p3', Int32(1),
        Int32(Col.Count('{"_id":"p3","a":2,"b":1}')));

      Def := Cat.CreateCollection('tagged');
      Col := TSuzuneCollection.Create(Tx, Cat, Def);
      Col.CreateUniqueIndex('tags_u', 'tags');
      Col.InsertOne('{"_id":"t1","tags":["x","y"]}');
      Caught := False;
      try
        Col.InsertOne('{"_id":"t2","tags":["y"]}');
      except
        on E: ESuzuneDuplicateKeyError do Caught := True;
      end;
      AssertTrue('duplicate multikey value rejected', Caught);
      Col.InsertOne('{"_id":"t3","tags":["z"]}');
      Col.InsertOne('{"_id":"t4","tags":[]}');
      Caught := False;
      try
        Col.InsertOne('{"_id":"t5","tags":[]}');
      except
        on E: ESuzuneDuplicateKeyError do Caught := True;
      end;
      AssertTrue('second empty array rejected by unique index', Caught);

      Caught := False;
      try
        Col.UpdateOne('{"_id":"t3"}', '{"$set":{"tags":["x"]}}');
      except
        on E: ESuzuneDuplicateKeyError do Caught := True;
      end;
      AssertTrue('update to duplicate multikey value rejected', Caught);
      AssertTrue('update array to unique value',
        Col.UpdateOne('{"_id":"t3"}', '{"$set":{"tags":["w"]}}'));

      Def := Cat.CreateCollection('dups');
      Col := TSuzuneCollection.Create(Tx, Cat, Def);
      Col.InsertOne('{"_id":"d1","k":5}');
      Col.InsertOne('{"_id":"d2","k":5}');
      Caught := False;
      try
        Col.CreateUniqueIndex('k_u', 'k');
      except
        on E: ESuzuneDuplicateKeyError do Caught := True;
      end;
      AssertTrue('unique index creation detects duplicates', Caught);
      Defs := Col.IndexDefinitions();
      AssertEquals('failed unique index not registered', Int32(0),
        Int32(Length(Defs)));
      AssertEquals('documents intact after failed index build', Int32(2),
        Int32(Col.Count('{}')));

      AssertTrue('fix duplicate value',
        Col.UpdateOne('{"_id":"d2"}', '{"$set":{"k":6}}'));
      Col.CreateUniqueIndex('k_u', 'k');
      Defs := Col.IndexDefinitions();
      AssertEquals('index registered after fix', Int32(1),
        Int32(Length(Defs)));
      AssertTrue('registered index is unique', Defs[0].Unique);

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

      AssertTrue('pairs collection survives reopen',
        Cat.FindCollection('pairs', Def));
      Col := TSuzuneCollection.Create(Tx, Cat, Def);
      Defs := Col.IndexDefinitions();
      AssertEquals('composite unique index survives reopen', Int32(1),
        Int32(Length(Defs)));
      AssertTrue('composite unique flag survives reopen', Defs[0].Unique);
      AssertEquals('composite unique fields survive reopen', Int32(2),
        Int32(Length(Defs[0].Fields)));
      AssertEquals('pairs count after reopen', Int32(4),
        Int32(Col.Count('{}')));

      AssertTrue('tagged collection survives reopen',
        Cat.FindCollection('tagged', Def));
      Col := TSuzuneCollection.Create(Tx, Cat, Def);
      Defs := Col.IndexDefinitions();
      AssertEquals('tags unique index survives reopen', Int32(1),
        Int32(Length(Defs)));
      AssertTrue('tags unique flag survives reopen', Defs[0].Unique);
      AssertEquals('tagged count after reopen', Int32(3),
        Int32(Col.Count('{}')));

      AssertTrue('dups collection survives reopen',
        Cat.FindCollection('dups', Def));
      Col := TSuzuneCollection.Create(Tx, Cat, Def);
      Defs := Col.IndexDefinitions();
      AssertEquals('fixed unique index survives reopen', Int32(1),
        Int32(Length(Defs)));
      AssertTrue('fixed unique flag survives reopen', Defs[0].Unique);
      AssertEquals('dups count after reopen', Int32(2),
        Int32(Col.Count('{}')));

      Tx.Commit();
    finally
      Tx.Rollback();
    end;
  finally
    Db.Close();
  end;
end;

procedure TSuzuneQueryTest.TestDropIndex();
var
  Db: TSuzuneDatabase;
  Tx: TSuzuneTransaction;
  Cat: TSuzuneCatalog;
  Col: TSuzuneCollection;
  Def: TTableDef;
  Defs: TIndexDefArray;
  Before, After: TMetaPage;
begin
  Db := TSuzuneDatabase.Create(FPath);
  try
    Tx := Db.BeginWrite();
    try
      Cat := TSuzuneCatalog.Create(Tx);
      Def := Cat.CreateCollection('dropme');
      Col := TSuzuneCollection.Create(Tx, Cat, Def);
      Col.InsertOne('{"_id":"a","age":25,"name":"Ada"}');
      Col.InsertOne('{"_id":"b","age":35,"name":"Bob"}');
      Col.InsertOne('{"_id":"c","age":45,"name":"Cy"}');
      Col.CreateIndex('age_idx', 'age');
      Col.CreateIndex('name_idx', 'name');
      AssertEquals('two indexes before drop', Int32(2),
        Int32(Length(Col.IndexDefinitions())));
      AssertEquals('indexed age query', Int32(1),
        Int32(Col.Count('{"age":25}')));
      AssertEquals('age index used', 'age_idx', Col.LastIndexUsed());

      Before := Tx.MetaInfo();
      AssertTrue('drop age index', Col.DropIndex('age_idx'));
      After := Tx.MetaInfo();
      AssertTrue('dropping an index frees pages',
        After.FreeCount > Before.FreeCount);
      AssertFalse('drop missing index is false', Col.DropIndex('no_such_idx'));
      Defs := Col.IndexDefinitions();
      AssertEquals('one index after drop', Int32(1), Int32(Length(Defs)));
      AssertEquals('remaining index is name_idx', 'name_idx', Defs[0].Name);

      AssertEquals('age query still correct after drop', Int32(1),
        Int32(Col.Count('{"age":25}')));
      AssertEquals('age query falls back after drop', '',
        Col.LastIndexUsed());
      AssertEquals('name query still indexed', Int32(1),
        Int32(Col.Count('{"name":"Bob"}')));
      AssertEquals('name index still used', 'name_idx',
        Col.LastIndexUsed());

      Col.CreateIndex('age_idx', 'age');
      AssertEquals('age query reindexed', Int32(1),
        Int32(Col.Count('{"age":25}')));
      AssertEquals('recreated age index used', 'age_idx',
        Col.LastIndexUsed());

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
      AssertTrue('dropped-index collection survives reopen',
        Cat.FindCollection('dropme', Def));
      Col := TSuzuneCollection.Create(Tx, Cat, Def);
      Defs := Col.IndexDefinitions();
      AssertEquals('two indexes after reopen', Int32(2),
        Int32(Length(Defs)));
      AssertTrue('drop name index', Col.DropIndex('name_idx'));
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
      AssertTrue('drop collection survives reopen 2',
        Cat.FindCollection('dropme', Def));
      Col := TSuzuneCollection.Create(Tx, Cat, Def);
      Defs := Col.IndexDefinitions();
      AssertEquals('dropped index stays gone', Int32(1),
        Int32(Length(Defs)));
      AssertEquals('remaining index after reopen', 'age_idx', Defs[0].Name);
      AssertEquals('age query indexed after reopen', Int32(1),
        Int32(Col.Count('{"age":25}')));
      AssertEquals('age index used after reopen', 'age_idx',
        Col.LastIndexUsed());
      AssertEquals('name query falls back after reopen', Int32(1),
        Int32(Col.Count('{"name":"Bob"}')));
      AssertEquals('no index used for name', '', Col.LastIndexUsed());
      AssertEquals('all documents still present', Int32(3),
        Int32(Col.Count('{}')));
      Tx.Commit();
    finally
      Tx.Rollback();
    end;
  finally
    Db.Close();
  end;
end;

procedure TSuzuneQueryTest.TestDropLargeIndex();
const
  DocCount = 250;
var
  Db: TSuzuneDatabase;
  Tx: TSuzuneTransaction;
  Cat: TSuzuneCatalog;
  Col: TSuzuneCollection;
  Def: TTableDef;
  Defs: TIndexDefArray;
  Before, After: TMetaPage;
  I: Int;
begin
  Db := TSuzuneDatabase.Create(FPath);
  try
    Tx := Db.BeginWrite();
    try
      Cat := TSuzuneCatalog.Create(Tx);
      Def := Cat.CreateCollection('bigdrop');
      Col := TSuzuneCollection.Create(Tx, Cat, Def);
      Col.CreateIndex('n_idx', 'n');
      Col.CreateIndex('tag_idx', 'tag');

      for I := 1 to DocCount do
        Col.InsertOne('{"_id":"id' + IntToStr(I) + '","n":' + IntToStr(I) +
          ',"tag":"common"}');

      AssertEquals('large indexed count', Int32(DocCount),
        Int32(Col.Count('{}')));
      AssertEquals('large index equality', Int32(1),
        Int32(Col.Count('{"n":150}')));
      AssertEquals('n index used', 'n_idx', Col.LastIndexUsed());
      AssertEquals('large posting list', Int32(DocCount),
        Int32(Col.Count('{"tag":"common"}')));
      AssertEquals('tag index used', 'tag_idx', Col.LastIndexUsed());

      Before := Tx.MetaInfo();
      AssertTrue('drop large n index', Col.DropIndex('n_idx'));
      After := Tx.MetaInfo();
      AssertTrue('drop frees pages for large n index',
        After.FreeCount > Before.FreeCount);

      Before := Tx.MetaInfo();
      AssertTrue('drop large tag index', Col.DropIndex('tag_idx'));
      After := Tx.MetaInfo();
      AssertTrue('drop frees pages for large tag index',
        After.FreeCount > Before.FreeCount);

      Defs := Col.IndexDefinitions();
      AssertEquals('all large indexes dropped', Int32(0),
        Int32(Length(Defs)));
      AssertEquals('n query after drop', Int32(1),
        Int32(Col.Count('{"n":150}')));
      AssertEquals('n falls back after drop', '', Col.LastIndexUsed());
      AssertEquals('tag query after drop', Int32(DocCount),
        Int32(Col.Count('{"tag":"common"}')));
      AssertEquals('tag falls back after drop', '', Col.LastIndexUsed());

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
      AssertTrue('large-drop collection survives reopen',
        Cat.FindCollection('bigdrop', Def));
      Col := TSuzuneCollection.Create(Tx, Cat, Def);
      Defs := Col.IndexDefinitions();
      AssertEquals('dropped large indexes stay gone', Int32(0),
        Int32(Length(Defs)));
      AssertEquals('large-drop documents survive', Int32(DocCount),
        Int32(Col.Count('{}')));
      AssertEquals('large-drop n query after reopen', Int32(1),
        Int32(Col.Count('{"n":150}')));
      AssertEquals('large-drop tag query after reopen', Int32(DocCount),
        Int32(Col.Count('{"tag":"common"}')));
      Tx.Commit();
    finally
      Tx.Rollback();
    end;
  finally
    Db.Close();
  end;
end;

procedure TSuzuneQueryTest.TestExistsIndexUse();
var
  Db: TSuzuneDatabase;
  Tx: TSuzuneTransaction;
  Cat: TSuzuneCatalog;
  Col: TSuzuneCollection;
  Def: TTableDef;
begin
  Db := TSuzuneDatabase.Create(FPath);
  try
    Tx := Db.BeginWrite();
    try
      Cat := TSuzuneCatalog.Create(Tx);
      Def := Cat.CreateCollection('exists_idx');
      Col := TSuzuneCollection.Create(Tx, Cat, Def);

      Col.InsertOne('{"_id":"e1","age":25,"name":"Ada"}');
      Col.InsertOne('{"_id":"e2","age":35,"name":"Bob"}');
      Col.InsertOne('{"_id":"e3","name":"Cy"}');
      Col.InsertOne('{"_id":"e4","age":null,"name":"Dee"}');
      Col.InsertOne('{"_id":"e5","age":[10,null],"name":"Eve"}');
      Col.InsertOne('{"_id":"e6","age":[],"name":"Fay"}');
      Col.InsertOne('{"_id":"e7","age":50}');
      Col.InsertOne('{"_id":"e8"}');

      Col.CreateIndex('age_idx', 'age');
      Col.CreateCompositeIndex('name_age_idx', ['name', 'age']);

      AssertEquals('missing age uses null key', Int32(2),
        Int32(Col.Count('{"age":{"$exists":false}}')));
      AssertEquals('missing age used age_idx', 'age_idx',
        Col.LastIndexUsed());

      AssertEquals('present age includes null and arrays', Int32(6),
        Int32(Col.Count('{"age":{"$exists":true}}')));
      AssertEquals('exists true falls back', '', Col.LastIndexUsed());

      AssertEquals('missing leading composite field', Int32(2),
        Int32(Col.Count('{"name":{"$exists":false}}')));
      AssertEquals('missing leading field used composite', 'name_age_idx',
        Col.LastIndexUsed());

      AssertEquals('both composite fields missing', Int32(1),
        Int32(Col.Count('{"name":{"$exists":false},' +
        '"age":{"$exists":false}}')));
      AssertEquals('both missing used composite', 'name_age_idx',
        Col.LastIndexUsed());

      AssertEquals('missing age with name equality', Int32(1),
        Int32(Col.Count('{"name":"Cy","age":{"$exists":false}}')));
      AssertEquals('mixed exists plan used composite', 'name_age_idx',
        Col.LastIndexUsed());
      AssertEquals('array-null field is not missing', Int32(0),
        Int32(Col.Count('{"name":"Eve","age":{"$exists":false}}')));

      AssertEquals('missing fields through $or', Int32(3),
        Int32(Col.Count('{"$or":[{"age":{"$exists":false}},' +
        '{"name":{"$exists":false}}]}')));
      AssertEquals('exists false $or used both indexes',
        'age_idx,name_age_idx', Col.LastIndexUsed());

      Tx.Commit();
    finally
      Tx.Rollback();
    end;
  finally
    Db.Close();
  end;
end;

procedure TSuzuneQueryTest.TestOrIndexPlanning();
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
      Def := Cat.CreateCollection('or_idx');
      Col := TSuzuneCollection.Create(Tx, Cat, Def);

      Col.InsertOne('{"_id":"o1","age":25,"name":"Ada","dept":"eng"}');
      Col.InsertOne('{"_id":"o2","age":35,"name":"Bob","dept":"ops"}');
      Col.InsertOne('{"_id":"o3","age":45,"name":"Cy","dept":"eng"}');
      Col.InsertOne('{"_id":"o4","age":40,"name":"Dee","dept":"ops"}');
      Col.InsertOne('{"_id":"o5","age":30,"name":"Eve"}');

      Col.CreateIndex('age_idx', 'age');
      Col.CreateIndex('name_idx', 'name');
      Col.CreateIndex('dept_idx', 'dept');

      AssertEquals('$or equality branches', Int32(2),
        Int32(Col.Count('{"$or":[{"age":25},{"name":"Bob"}]}')));
      AssertEquals('$or equality used indexes', 'age_idx,name_idx',
        Col.LastIndexUsed());
      Cursor := Col.Find('{"$or":[{"age":25},{"name":"Bob"}]}');
      AssertEquals('$or equality result order', 'o1,o2', IdList(Cursor));

      AssertEquals('$or range and equality', Int32(3),
        Int32(Col.Count('{"$or":[{"age":{"$gte":40}},{"dept":"eng"}]}')));
      AssertEquals('$or range used indexes', 'age_idx,dept_idx',
        Col.LastIndexUsed());

      AssertEquals('$or intersect top-level condition', Int32(1),
        Int32(Col.Count('{"dept":"eng",' +
        '"$or":[{"age":25},{"name":"Eve"}]}')));
      AssertEquals('$or intersection used indexes',
        'age_idx,dept_idx,name_idx', Col.LastIndexUsed());

      AssertEquals('$or nested in $and', Int32(1),
        Int32(Col.Count('{"$and":[{"$or":[{"age":25},{"dept":"eng"}]},' +
        '{"name":{"$ne":"Ada"}}]}')));
      AssertEquals('$or in $and used indexes', 'age_idx,dept_idx',
        Col.LastIndexUsed());

      AssertEquals('$or branch with $and', Int32(3),
        Int32(Col.Count('{"$or":[{"$and":[{"age":{"$gte":30}},' +
        '{"dept":"ops"}]},{"name":"Ada"}]}')));
      AssertEquals('$or branch $and used indexes',
        'age_idx,dept_idx,name_idx',
        Col.LastIndexUsed());

      AssertEquals('$or duplicate branch results', Int32(1),
        Int32(Col.Count('{"$or":[{"age":25},{"age":25}]}')));
      AssertEquals('$or duplicate branch used index', 'age_idx',
        Col.LastIndexUsed());

      AssertEquals('$or unindexed branch falls back', Int32(1),
        Int32(Col.Count('{"$or":[{"age":25},{"unknown":7}]}')));
      AssertEquals('$or unindexed branch no index', '',
        Col.LastIndexUsed());

      AssertEquals('top-level index with unindexed $or', Int32(1),
        Int32(Col.Count('{"dept":"eng",' +
        '"$or":[{"age":25},{"unknown":7}]}')));
      AssertEquals('top-level index still used', 'dept_idx',
        Col.LastIndexUsed());

      AssertEquals('multi-index query before drop', Int32(2),
        Int32(Col.Count('{"$or":[{"age":25},{"name":"Bob"}]}')));
      AssertEquals('multi-index report', 'age_idx,name_idx',
        Col.LastIndexUsed());
      AssertTrue('drop one index from multi-index report',
        Col.DropIndex('age_idx'));
      AssertEquals('dropping a reported index clears report', '',
        Col.LastIndexUsed());

      Tx.Commit();
    finally
      Tx.Rollback();
    end;
  finally
    Db.Close();
  end;
end;

procedure TSuzuneQueryTest.TestRangeSeekMany();
const
  DocCount = 300;
var
  Db: TSuzuneDatabase;
  Tx: TSuzuneTransaction;
  Cat: TSuzuneCatalog;
  Col: TSuzuneCollection;
  Def: TTableDef;
  I: Int;
begin
  Db := TSuzuneDatabase.Create(FPath);
  try
    Tx := Db.BeginWrite();
    try
      Cat := TSuzuneCatalog.Create(Tx);
      Def := Cat.CreateCollection('seekdata');
      Col := TSuzuneCollection.Create(Tx, Cat, Def);

      for I := 0 to DocCount - 1 do
        Col.InsertOne('{"_id":"id' + IntToStr(I) + '","n":' +
          IntToStr(I) + ',"grp":"g' + IntToStr(I mod 3) + '"}');

      Col.CreateIndex('n_idx', 'n');
      Col.CreateCompositeIndex('grp_n_idx', ['grp', 'n']);

      AssertEquals('range gte many', Int32(150),
        Int32(Col.Count('{"n":{"$gte":150}}')));
      AssertEquals('range gte used n_idx', 'n_idx', Col.LastIndexUsed());
      AssertEquals('range gt many', Int32(149),
        Int32(Col.Count('{"n":{"$gt":150}}')));
      AssertEquals('range lt many', Int32(50),
        Int32(Col.Count('{"n":{"$lt":50}}')));
      AssertEquals('range lte many', Int32(151),
        Int32(Col.Count('{"n":{"$lte":150}}')));
      AssertEquals('range bounded many', Int32(100),
        Int32(Col.Count('{"n":{"$gt":100,"$lte":200}}')));
      AssertEquals('range boundary gte zero', Int32(300),
        Int32(Col.Count('{"n":{"$gte":0}}')));
      AssertEquals('range boundary gt max', Int32(0),
        Int32(Col.Count('{"n":{"$gt":299}}')));
      AssertEquals('range boundary lt min', Int32(0),
        Int32(Col.Count('{"n":{"$lt":0}}')));
      AssertEquals('range boundary lte max', Int32(300),
        Int32(Col.Count('{"n":{"$lte":299}}')));

      AssertEquals('composite prefix many', Int32(100),
        Int32(Col.Count('{"grp":"g1"}')));
      AssertEquals('composite prefix used index', 'grp_n_idx',
        Col.LastIndexUsed());
      AssertEquals('composite prefix and gte', Int32(50),
        Int32(Col.Count('{"grp":"g1","n":{"$gte":150}}')));
      AssertEquals('composite prefix range used index', 'grp_n_idx',
        Col.LastIndexUsed());
      AssertEquals('composite prefix and lt', Int32(33),
        Int32(Col.Count('{"grp":"g2","n":{"$lt":100}}')));
      AssertEquals('composite bounded range', Int32(30),
        Int32(Col.Count('{"grp":"g0","n":{"$gt":0,"$lte":90}}')));
      AssertEquals('composite range at end', Int32(1),
        Int32(Col.Count('{"grp":"g2","n":{"$gte":299}}')));
      AssertEquals('composite range past end', Int32(0),
        Int32(Col.Count('{"grp":"g0","n":{"$gte":300}}')));
      AssertEquals('composite $in with range', Int32(2),
        Int32(Col.Count('{"grp":{"$in":["g1","g2"]},' +
        '"n":{"$gte":297}}')));
      AssertEquals('composite $in used index', 'grp_n_idx',
        Col.LastIndexUsed());
      AssertEquals('composite range zero', Int32(0),
        Int32(Col.Count('{"grp":"g1","n":{"$lt":0}}')));

      Tx.Commit();
    finally
      Tx.Rollback();
    end;
  finally
    Db.Close();
  end;
end;

procedure TSuzuneQueryTest.TestSparseIndexes();
var
  Db: TSuzuneDatabase;
  Tx: TSuzuneTransaction;
  Cat: TSuzuneCatalog;
  Col: TSuzuneCollection;
  Def: TTableDef;
  Defs: TIndexDefArray;
  Caught: Boolean;
begin
  Db := TSuzuneDatabase.Create(FPath);
  try
    Tx := Db.BeginWrite();
    try
      Cat := TSuzuneCatalog.Create(Tx);

      Def := Cat.CreateCollection('sparse_u');
      Col := TSuzuneCollection.Create(Tx, Cat, Def);
      Col.CreateUniqueIndex('email_su', 'email', [ioSparse]);
      Defs := Col.IndexDefinitions();
      AssertTrue('sparse unique flag', Defs[0].Unique and Defs[0].Sparse);

      Col.InsertOne('{"_id":"s1","email":"a@x"}');
      Col.InsertOne('{"_id":"s2","email":"b@x"}');
      Col.InsertOne('{"_id":"s3"}');
      Col.InsertOne('{"_id":"s4"}');
      Col.InsertOne('{"_id":"s5","email":null}');

      AssertEquals('sparse total count', Int32(5),
        Int32(Col.Count('{}')));
      AssertEquals('sparse equality', Int32(1),
        Int32(Col.Count('{"email":"a@x"}')));
      AssertEquals('sparse equality used index', 'email_su',
        Col.LastIndexUsed());
      AssertEquals('sparse null equality', Int32(1),
        Int32(Col.Count('{"email":null}')));
      AssertEquals('sparse null used index', 'email_su',
        Col.LastIndexUsed());
      AssertEquals('sparse $in', Int32(2),
        Int32(Col.Count('{"email":{"$in":["a@x",null]}}')));
      AssertEquals('sparse exists false scans', Int32(2),
        Int32(Col.Count('{"email":{"$exists":false}}')));
      AssertEquals('sparse exists false no index', '',
        Col.LastIndexUsed());
      AssertEquals('sparse exists true scans', Int32(3),
        Int32(Col.Count('{"email":{"$exists":true}}')));
      AssertEquals('sparse exists true no index', '',
        Col.LastIndexUsed());

      AssertEquals('sparse $or equality', Int32(2),
        Int32(Col.Count('{"$or":[{"email":"a@x"},{"email":"b@x"}]}')));
      AssertEquals('sparse $or equality used index', 'email_su',
        Col.LastIndexUsed());
      AssertEquals('sparse $or with exists scans', Int32(3),
        Int32(Col.Count('{"$or":[{"email":{"$exists":false}},' +
        '{"email":"a@x"}]}')));
      AssertEquals('sparse $or with exists no index', '',
        Col.LastIndexUsed());

      Caught := False;
      try
        Col.InsertOne('{"_id":"s6","email":null}');
      except
        on E: ESuzuneDuplicateKeyError do Caught := True;
      end;
      AssertTrue('sparse duplicate explicit null rejected', Caught);

      Caught := False;
      try
        Col.InsertOne('{"_id":"s7","email":"a@x"}');
      except
        on E: ESuzuneDuplicateKeyError do Caught := True;
      end;
      AssertTrue('sparse duplicate present value rejected', Caught);

      AssertTrue('unset sparse unique field',
        Col.UpdateOne('{"_id":"s1"}', '{"$unset":{"email":1}}'));
      AssertEquals('unset removed sparse value', Int32(0),
        Int32(Col.Count('{"email":"a@x"}')));
      Col.InsertOne('{"_id":"s8","email":"a@x"}');
      AssertEquals('sparse value reusable after unset', Int32(1),
        Int32(Col.Count('{"email":"a@x"}')));
      AssertTrue('set sparse field on missing document',
        Col.UpdateOne('{"_id":"s3"}', '{"$set":{"email":"d@x"}}'));
      AssertEquals('newly set sparse value indexed', Int32(1),
        Int32(Col.Count('{"email":"d@x"}')));

      Def := Cat.CreateCollection('sparse_c');
      Col := TSuzuneCollection.Create(Tx, Cat, Def);
      Col.InsertOne('{"_id":"p1","a":1,"b":1}');
      Col.InsertOne('{"_id":"p2","a":1}');
      Col.InsertOne('{"_id":"p3","a":2,"b":2}');
      Col.InsertOne('{"_id":"p5","b":5}');
      Col.InsertOne('{"_id":"p6"}');
      Col.CreateCompositeIndex('ab_sidx', ['a', 'b'], [ioSparse]);

      AssertEquals('sparse composite prefix scans', Int32(2),
        Int32(Col.Count('{"a":1}')));
      AssertEquals('sparse composite prefix no index', '',
        Col.LastIndexUsed());
      AssertEquals('sparse composite exact', Int32(1),
        Int32(Col.Count('{"a":1,"b":1}')));
      AssertEquals('sparse composite exact used index', 'ab_sidx',
        Col.LastIndexUsed());
      AssertEquals('sparse composite range', Int32(1),
        Int32(Col.Count('{"a":1,"b":{"$gte":1}}')));
      AssertEquals('sparse composite range used index', 'ab_sidx',
        Col.LastIndexUsed());
      AssertEquals('sparse composite exists false scans', Int32(2),
        Int32(Col.Count('{"a":{"$exists":false}}')));
      AssertEquals('sparse composite exists false no index', '',
        Col.LastIndexUsed());
      AssertEquals('sparse composite missing trailing field scans',
        Int32(1), Int32(Col.Count('{"a":1,"b":{"$exists":false}}')));
      AssertEquals('sparse composite missing trailing no index', '',
        Col.LastIndexUsed());

      Def := Cat.CreateCollection('sparse_cu');
      Col := TSuzuneCollection.Create(Tx, Cat, Def);
      Col.CreateCompositeIndex('ab_u', ['a', 'b'], [ioUnique, ioSparse]);
      Col.InsertOne('{"_id":"q1","a":1,"b":1}');
      Col.InsertOne('{"_id":"q2","a":1}');
      Col.InsertOne('{"_id":"q3","a":1}');
      Col.InsertOne('{"_id":"q4","a":2,"b":2}');
      Col.InsertOne('{"_id":"q7","a":1,"b":2}');
      Col.InsertOne('{"_id":"q10","a":1,"b":null}');

      Caught := False;
      try
        Col.InsertOne('{"_id":"q5","a":1,"b":1}');
      except
        on E: ESuzuneDuplicateKeyError do Caught := True;
      end;
      AssertTrue('sparse composite duplicate rejected', Caught);

      Caught := False;
      try
        Col.InsertOne('{"_id":"q11","a":1,"b":null}');
      except
        on E: ESuzuneDuplicateKeyError do Caught := True;
      end;
      AssertTrue('sparse composite duplicate null rejected', Caught);

      AssertEquals('sparse composite unique total', Int32(6),
        Int32(Col.Count('{}')));
      AssertEquals('sparse composite unique exact', Int32(1),
        Int32(Col.Count('{"a":1,"b":1}')));
      AssertEquals('sparse composite unique exact used index', 'ab_u',
        Col.LastIndexUsed());
      AssertEquals('sparse composite unique prefix scans', Int32(5),
        Int32(Col.Count('{"a":1}')));
      AssertEquals('sparse composite unique prefix no index', '',
        Col.LastIndexUsed());
      AssertEquals('sparse composite unique null', Int32(1),
        Int32(Col.Count('{"a":1,"b":null}')));
      AssertEquals('sparse composite unique null used index', 'ab_u',
        Col.LastIndexUsed());

      Def := Cat.CreateCollection('sparse_build');
      Col := TSuzuneCollection.Create(Tx, Cat, Def);
      Col.InsertOne('{"_id":"d1"}');
      Col.InsertOne('{"_id":"d2"}');
      Col.InsertOne('{"_id":"d3","email":"z@x"}');
      Col.CreateUniqueIndex('email_sb', 'email', [ioSparse]);
      Defs := Col.IndexDefinitions();
      AssertTrue('sparse build index flag', Defs[0].Unique and Defs[0].Sparse);
      AssertEquals('sparse build equality', Int32(1),
        Int32(Col.Count('{"email":"z@x"}')));
      AssertEquals('sparse build equality used index', 'email_sb',
        Col.LastIndexUsed());
      AssertEquals('sparse build missing scans', Int32(2),
        Int32(Col.Count('{"email":{"$exists":false}}')));
      AssertEquals('sparse build missing no index', '',
        Col.LastIndexUsed());

      Caught := False;
      try
        Col.InsertOne('{"_id":"d4","email":"z@x"}');
      except
        on E: ESuzuneDuplicateKeyError do Caught := True;
      end;
      AssertTrue('sparse build duplicate rejected', Caught);
      Col.InsertOne('{"_id":"d5"}');
      AssertEquals('sparse build total', Int32(4),
        Int32(Col.Count('{}')));

      Def := Cat.CreateCollection('sparse_single');
      Col := TSuzuneCollection.Create(Tx, Cat, Def);
      Col.InsertOne('{"_id":"z1","v":1}');
      Col.InsertOne('{"_id":"z2"}');
      Col.CreateIndex('v_sidx', 'v', [ioSparse]);
      AssertEquals('sparse single equality', Int32(1),
        Int32(Col.Count('{"v":1}')));
      AssertEquals('sparse single used index', 'v_sidx',
        Col.LastIndexUsed());
      AssertEquals('sparse single exists scans', Int32(1),
        Int32(Col.Count('{"v":{"$exists":false}}')));
      AssertEquals('sparse single exists no index', '',
        Col.LastIndexUsed());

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

      AssertTrue('sparse_u survives reopen',
        Cat.FindCollection('sparse_u', Def));
      Col := TSuzuneCollection.Create(Tx, Cat, Def);
      Defs := Col.IndexDefinitions();
      AssertTrue('sparse_u flags survive reopen',
        Defs[0].Unique and Defs[0].Sparse);
      Caught := False;
      try
        Col.InsertOne('{"_id":"s9","email":"a@x"}');
      except
        on E: ESuzuneDuplicateKeyError do Caught := True;
      end;
      AssertTrue('sparse unique survives reopen', Caught);
      Col.InsertOne('{"_id":"s10"}');
      AssertEquals('sparse_u count after reopen', Int32(7),
        Int32(Col.Count('{}')));

      AssertTrue('sparse_c survives reopen',
        Cat.FindCollection('sparse_c', Def));
      Col := TSuzuneCollection.Create(Tx, Cat, Def);
      Defs := Col.IndexDefinitions();
      AssertTrue('sparse_c flags survive reopen',
        Defs[0].Sparse and not Defs[0].Unique);
      AssertEquals('sparse_c exact after reopen', Int32(1),
        Int32(Col.Count('{"a":1,"b":1}')));
      AssertEquals('sparse_c index used after reopen', 'ab_sidx',
        Col.LastIndexUsed());
      AssertEquals('sparse_c prefix after reopen', Int32(2),
        Int32(Col.Count('{"a":1}')));
      AssertEquals('sparse_c prefix no index after reopen', '',
        Col.LastIndexUsed());

      AssertTrue('sparse_cu survives reopen',
        Cat.FindCollection('sparse_cu', Def));
      Col := TSuzuneCollection.Create(Tx, Cat, Def);
      Defs := Col.IndexDefinitions();
      AssertTrue('sparse_cu flags survive reopen',
        Defs[0].Sparse and Defs[0].Unique);
      AssertEquals('sparse_cu total after reopen', Int32(6),
        Int32(Col.Count('{}')));

      AssertTrue('sparse_build survives reopen',
        Cat.FindCollection('sparse_build', Def));
      Col := TSuzuneCollection.Create(Tx, Cat, Def);
      Defs := Col.IndexDefinitions();
      AssertTrue('sparse_build flags survive reopen',
        Defs[0].Sparse and Defs[0].Unique);
      AssertEquals('sparse_build total after reopen', Int32(4),
        Int32(Col.Count('{}')));

      Tx.Commit();
    finally
      Tx.Rollback();
    end;
  finally
    Db.Close();
  end;
end;

procedure TSuzuneQueryTest.TestLargeIntegerRange();
var
  Db: TSuzuneDatabase;
  Tx: TSuzuneTransaction;
  Cat: TSuzuneCatalog;
  Col: TSuzuneCollection;
  Def: TTableDef;
begin
  Db := TSuzuneDatabase.Create(FPath);
  try
    Tx := Db.BeginWrite();
    try
      Cat := TSuzuneCatalog.Create(Tx);
      Def := Cat.CreateCollection('bigints');
      Col := TSuzuneCollection.Create(Tx, Cat, Def);

      Col.InsertOne('{"_id":"i1","n":9007199254740992}');
      Col.InsertOne('{"_id":"i2","n":9007199254740993}');
      Col.InsertOne('{"_id":"i3","n":9007199254740994}');
      Col.InsertOne('{"_id":"i4","n":9007199254740996}');
      Col.CreateIndex('n_idx', 'n');

      AssertEquals('large integer equality', Int32(1),
        Int32(Col.Count('{"n":9007199254740993}')));
      AssertEquals('large integer equality used index', 'n_idx',
        Col.LastIndexUsed());
      AssertEquals('large integer strict gt', Int32(3),
        Int32(Col.Count('{"n":{"$gt":9007199254740992}}')));
      AssertEquals('large integer strict gt used index', 'n_idx',
        Col.LastIndexUsed());
      AssertEquals('large integer strict lt', Int32(1),
        Int32(Col.Count('{"n":{"$lt":9007199254740993}}')));
      AssertEquals('large integer gte', Int32(3),
        Int32(Col.Count('{"n":{"$gte":9007199254740993}}')));
      AssertEquals('large integer lte', Int32(2),
        Int32(Col.Count('{"n":{"$lte":9007199254740993}}')));
      AssertEquals('large integer $in', Int32(2),
        Int32(Col.Count('{"n":{"$in":[9007199254740993,' +
        '9007199254740996]}}')));

      Tx.Commit();
    finally
      Tx.Rollback();
    end;
  finally
    Db.Close();
  end;
end;

procedure TSuzuneQueryTest.TestNestedArrayIndexing();
var
  Db: TSuzuneDatabase;
  Tx: TSuzuneTransaction;
  Cat: TSuzuneCatalog;
  Col: TSuzuneCollection;
  Def: TTableDef;
begin
  Db := TSuzuneDatabase.Create(FPath);
  try
    Tx := Db.BeginWrite();
    try
      Cat := TSuzuneCatalog.Create(Tx);
      Def := Cat.CreateCollection('nested');
      Col := TSuzuneCollection.Create(Tx, Cat, Def);

      Col.InsertOne('{"_id":"a1","grp":"g","tags":[[10],[20,30]]}');
      Col.InsertOne('{"_id":"a2","grp":"g","tags":[5]}');
      Col.InsertOne('{"_id":"a3","grp":"g","tags":[[40]]}');
      Col.InsertOne('{"_id":"a4","grp":"g","tags":[[15],25]}');
      Col.InsertOne('{"_id":"a5","grp":"h","tags":[[50]]}');
      Col.CreateIndex('tags_idx', 'tags');
      Col.CreateCompositeIndex('gt_idx', ['grp', 'tags']);

      AssertEquals('nested array gte', Int32(4),
        Int32(Col.Count('{"tags":{"$gte":10}}')));
      AssertEquals('nested array gte used index', 'tags_idx',
        Col.LastIndexUsed());
      AssertEquals('nested array gt', Int32(4),
        Int32(Col.Count('{"tags":{"$gt":15}}')));
      AssertEquals('nested array lt', Int32(1),
        Int32(Col.Count('{"tags":{"$lt":10}}')));
      AssertEquals('nested array lte', Int32(2),
        Int32(Col.Count('{"tags":{"$lte":10}}')));
      AssertEquals('nested array scalar equality stays false', Int32(0),
        Int32(Col.Count('{"tags":10}')));
      AssertEquals('nested array $in scalar', Int32(1),
        Int32(Col.Count('{"tags":{"$in":[10,25]}}')));

      AssertEquals('nested array composite range', Int32(3),
        Int32(Col.Count('{"grp":"g","tags":{"$gte":10}}')));
      AssertEquals('nested array composite used index', 'gt_idx',
        Col.LastIndexUsed());

      Tx.Commit();
    finally
      Tx.Rollback();
    end;
  finally
    Db.Close();
  end;
end;

procedure TSuzuneQueryTest.TestLegacyIndexDefinitions();
var
  Db: TSuzuneDatabase;
  Tx: TSuzuneTransaction;
  Cat: TSuzuneCatalog;
  Col: TSuzuneCollection;
  Def: TTableDef;
  Defs: TIndexDefArray;
  Root4, Root5, Root6, CatRoot: TPageNo;
  P: TPageBuffer;
  Payload: TPagePayload;
  Kind: TPageKind;
  IndexTree: TSuzuneBTree;
  Vals, KeyVals: TValueArray;
  Key: string;
  Parsed: TJSONData;
  Doc: TJSONObject;
  Keys, Posting: TStringList;
  I, J: Int;
begin
  Db := TSuzuneDatabase.Create(FPath);
  try
    Tx := Db.BeginWrite();
    try
      Cat := TSuzuneCatalog.Create(Tx);
      Def := Cat.CreateCollection('legacycoll');
      Col := TSuzuneCollection.Create(Tx, Cat, Def);
      Col.InsertOne('{"_id":"l1","age":21,"name":"Ada"}');
      Col.InsertOne('{"_id":"l2","age":31,"name":"Bob"}');
      Col.CreateIndex('old5', 'name');

      // Build old4's tree with the legacy Float64 numeric encoding, as a
      // database written before exact numeric keys would have it.
      IndexTree := TSuzuneBTree.Create(Tx, 0);
      Parsed := GetJSON('{"age":21}');
      Doc := TJSONObject(Parsed);
      Keys := EncodeCompositeIndexKeys(Doc, ['age'], False,
        IndexEncodingLegacy);
      Posting := TStringList.Create();
      Posting.Add('sl1');
      for J := 0 to Keys.Count - 1 do
        IndexTree.Put(Keys[J], EncodePostingList(Posting));
      Parsed := GetJSON('{"age":31}');
      Doc := TJSONObject(Parsed);
      Keys := EncodeCompositeIndexKeys(Doc, ['age'], False,
        IndexEncodingLegacy);
      Posting := TStringList.Create();
      Posting.Add('sl2');
      for J := 0 to Keys.Count - 1 do
        IndexTree.Put(Keys[J], EncodePostingList(Posting));
      Root4 := IndexTree.RootPage();

      // An old sparse index definition (6+N values, no encoding version)
      // over an empty tree.
      IndexTree := TSuzuneBTree.Create(Tx, 0);
      Root6 := IndexTree.RootPage();

      Defs := Col.IndexDefinitions();
      Root5 := 0;
      for I := 0 to High(Defs) do
        if Defs[I].Name = 'old5' then
          Root5 := Defs[I].RootPage;
      AssertTrue('legacy roots found', (Root4 <> 0) and (Root5 <> 0));

      Kind := Tx.ReadPage(1, P);
      AssertTrue('catalog page is data', Kind = pkData);
      ExtractPayload(P, Payload);
      CatRoot := ReadUInt32LE(Payload, 4);
      AssertTrue('index catalog root found', CatRoot <> 0);
      IndexTree := TSuzuneBTree.Create(Tx, CatRoot);

      // Legacy 4-value definition: name, collection, field path, root page.
      SetLength(Vals, 4);
      Vals[0] := TextValue('old4');
      Vals[1] := TextValue('legacycoll');
      Vals[2] := TextValue('age');
      Vals[3] := IntValue(Int64(Root4));
      SetLength(KeyVals, 2);
      KeyVals[0] := TextValue('legacycoll');
      KeyVals[1] := TextValue('old4');
      Key := EncodeValues(KeyVals);
      IndexTree.Put(Key, EncodeValues(Vals));

      // Old 5+N definition without the trailing sparse flag.
      SetLength(Vals, 6);
      Vals[0] := TextValue('old5');
      Vals[1] := TextValue('legacycoll');
      Vals[2] := IntValue(1);
      Vals[3] := IntValue(1);
      Vals[4] := IntValue(Int64(Root5));
      Vals[5] := TextValue('name');
      KeyVals[1] := TextValue('old5');
      Key := EncodeValues(KeyVals);
      IndexTree.Put(Key, EncodeValues(Vals));

      // Old 6+N definition with the sparse flag but no encoding version.
      SetLength(Vals, 7);
      Vals[0] := TextValue('old6');
      Vals[1] := TextValue('legacycoll');
      Vals[2] := IntValue(1);
      Vals[3] := IntValue(0);
      Vals[4] := IntValue(Int64(Root6));
      Vals[5] := TextValue('tag');
      Vals[6] := IntValue(1);
      KeyVals[1] := TextValue('old6');
      Key := EncodeValues(KeyVals);
      IndexTree.Put(Key, EncodeValues(Vals));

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
      AssertTrue('legacy collection survives',
        Cat.FindCollection('legacycoll', Def));
      Col := TSuzuneCollection.Create(Tx, Cat, Def);
      Defs := Col.IndexDefinitions();
      AssertEquals('legacy definitions count', Int32(3),
        Int32(Length(Defs)));
      Root4 := 0;
      Root5 := 0;
      Root6 := 0;
      for I := 0 to High(Defs) do
        if Defs[I].Name = 'old4' then
        begin
          Root4 := Defs[I].RootPage;
          AssertEquals('legacy4 field', 'age', Defs[I].Fields[0]);
          AssertFalse('legacy4 not unique', Defs[I].Unique);
          AssertFalse('legacy4 not sparse', Defs[I].Sparse);
          AssertEquals('legacy4 encoding', Int32(IndexEncodingLegacy),
            Int32(Defs[I].EncodingVersion));
        end
        else if Defs[I].Name = 'old5' then
        begin
          Root5 := Defs[I].RootPage;
          AssertEquals('legacy5 field', 'name', Defs[I].Fields[0]);
          AssertTrue('legacy5 unique flag', Defs[I].Unique);
          AssertFalse('legacy5 not sparse', Defs[I].Sparse);
          AssertEquals('legacy5 encoding', Int32(IndexEncodingLegacy),
            Int32(Defs[I].EncodingVersion));
        end
        else if Defs[I].Name = 'old6' then
        begin
          Root6 := Defs[I].RootPage;
          AssertEquals('legacy6 field', 'tag', Defs[I].Fields[0]);
          AssertFalse('legacy6 not unique', Defs[I].Unique);
          AssertTrue('legacy6 sparse flag', Defs[I].Sparse);
          AssertEquals('legacy6 encoding', Int32(IndexEncodingLegacy),
            Int32(Defs[I].EncodingVersion));
        end;
      AssertTrue('legacy roots preserved',
        (Root4 <> 0) and (Root5 <> 0) and (Root6 <> 0));

      AssertEquals('legacy index query age', Int32(1),
        Int32(Col.Count('{"age":31}')));
      AssertEquals('legacy index used age', 'old4', Col.LastIndexUsed());
      AssertEquals('legacy index query name', Int32(1),
        Int32(Col.Count('{"name":"Ada"}')));
      AssertEquals('legacy index used name', 'old5', Col.LastIndexUsed());
      Tx.Commit();
    finally
      Tx.Rollback();
    end;
  finally
    Db.Close();
  end;
end;

procedure TSuzuneQueryTest.TestPrimaryIdLookupFastPath();
var
  Db: TSuzuneDatabase;
  Tx: TSuzuneTransaction;
  Cat: TSuzuneCatalog;
  Def: TTableDef;
  Col: TSuzuneCollection;
  Raw: string;
begin
  Db := TSuzuneDatabase.Create(FPath);
  try
    Tx := Db.BeginWrite();
    try
      Cat := TSuzuneCatalog.Create(Tx);
      Def := Cat.CreateCollection('people');
      Col := TSuzuneCollection.Create(Tx, Cat, Def);
      Col.InsertOne('{"_id":"a","name":"Ada","age":36}');
      Col.InsertOne('{"_id":7,"name":"Seven","age":7}');
      Col.InsertOne('{"_id":"b","name":"Bob","age":25}');
      Col.CreateIndex('age_idx', 'age');

      AssertTrue('string id found',
        Col.FindOne('{"_id":"a"}', Raw));
      AssertContains('string id document', '"name":"Ada"', Raw);
      AssertTrue('integer id found',
        Col.FindOne('{"_id":7}', Raw));
      AssertContains('integer id document', '"name":"Seven"', Raw);
      AssertTrue('$eq id found',
        Col.FindOne('{"_id":{"$eq":"b"}}', Raw));
      AssertEquals('primary lookup uses no secondary index', '',
        Col.LastIndexUsed());
      AssertEquals('count by string id', Int32(1),
        Int32(Col.Count('{"_id":"a"}')));
      AssertEquals('count by integer id', Int32(1),
        Int32(Col.Count('{"_id":7}')));
      AssertTrue('id plus matching condition',
        Col.FindOne('{"_id":"a","age":36}', Raw));
      AssertFalse('id plus failing condition',
        Col.FindOne('{"_id":"a","age":99}', Raw));
      AssertFalse('missing id', Col.FindOne('{"_id":"missing"}', Raw));
      AssertEquals('non-exact _id falls back to scan', Int32(2),
        Int32(Col.Count('{"_id":{"$in":["a","b"]}}')));

      AssertEquals('indexed age query', Int32(1),
        Int32(Col.Count('{"age":36}')));
      AssertEquals('secondary index reported', 'age_idx',
        Col.LastIndexUsed());
      AssertEquals('primary lookup after indexed query', Int32(1),
        Int32(Col.Count('{"_id":"a"}')));
      AssertEquals('primary lookup clears LastIndexUsed', '',
        Col.LastIndexUsed());
      Tx.Commit();
    finally
      Tx.Rollback();
    end;
  finally
    Db.Close();
  end;
end;

procedure TSuzuneQueryTest.TestEmptyFilterFastPaths();
var
  Db: TSuzuneDatabase;
  Tx: TSuzuneTransaction;
  Cat: TSuzuneCatalog;
  Def: TTableDef;
  Col: TSuzuneCollection;
  Cursor: TSuzuneDocumentCursor;
  Raw: string;
begin
  Db := TSuzuneDatabase.Create(FPath);
  try
    Tx := Db.BeginWrite();
    try
      Cat := TSuzuneCatalog.Create(Tx);
      Def := Cat.CreateCollection('docs');
      Col := TSuzuneCollection.Create(Tx, Cat, Def);
      // Auto-generated ids reserve the empty key in the document tree.
      Col.InsertOne('{"name":"auto1","age":10}');
      Col.InsertOne('{"name":"auto2","age":20}');
      Col.InsertOne('{"_id":"x","name":"explicit","age":30}');
      Col.CreateIndex('age_idx', 'age');

      AssertEquals('indexed query before empty count', Int32(1),
        Int32(Col.Count('{"age":20}')));
      AssertEquals('indexed query reports index', 'age_idx',
        Col.LastIndexUsed());
      AssertEquals('empty count excludes reserved key', Int32(3),
        Int32(Col.Count('{}')));
      AssertEquals('empty count clears LastIndexUsed', '',
        Col.LastIndexUsed());

      Cursor := Col.Find('{}');
      AssertEquals('empty find count', Int32(3), Int32(Cursor.Count()));
      AssertEquals('empty find clears LastIndexUsed', '',
        Col.LastIndexUsed());
      AssertTrue('empty find one', Col.FindOne('{}', Raw));
      AssertContains('empty find one returns a document', '"age":', Raw);

      Cursor := Col.Find('{}').Sort('{"age":-1}').
        Project('{"_id":0,"name":1,"age":1}');
      AssertEquals('sorted projected count', Int32(3),
        Int32(Cursor.Count()));
      AssertTrue('sorted first row', Cursor.Next(Raw));
      AssertContains('sorted highest age first', '"age":30', Raw);
      AssertTrue('sorted second row', Cursor.Next(Raw));
      AssertContains('sorted middle row', '"age":20', Raw);

      // Empty collections: no reserved key yet, count zero.
      Def := Cat.CreateCollection('empty');
      Col := TSuzuneCollection.Create(Tx, Cat, Def);
      AssertEquals('empty collection count', Int32(0),
        Int32(Col.Count('{}')));
      AssertFalse('empty collection find one', Col.FindOne('{}', Raw));
      AssertEquals('empty collection find', Int32(0),
        Int32(Col.Find('{}').Count()));
      Tx.Commit();
    finally
      Tx.Rollback();
    end;
  finally
    Db.Close();
  end;
end;

procedure TSuzuneQueryTest.TestUpdateDeleteSinglePassAndClone();
var
  Db: TSuzuneDatabase;
  Tx: TSuzuneTransaction;
  Cat: TSuzuneCatalog;
  Def: TTableDef;
  Col: TSuzuneCollection;
  Raw: string;
begin
  Db := TSuzuneDatabase.Create(FPath);
  try
    Tx := Db.BeginWrite();
    try
      Cat := TSuzuneCatalog.Create(Tx);
      Def := Cat.CreateCollection('people');
      Col := TSuzuneCollection.Create(Tx, Cat, Def);
      Col.InsertOne('{"_id":"a","age":20,"tags":["x"],' +
        '"profile":{"city":"A"}}');
      Col.InsertOne('{"_id":"b","age":30,"tags":["y"],' +
        '"profile":{"city":"B"}}');
      Col.CreateIndex('age_idx', 'age');
      Col.CreateIndex('city_idx', 'profile.city');
      Col.CreateIndex('tag_idx', 'tags');

      // Old-document clone must keep the old index keys intact for removal,
      // while the new document updates them.
      AssertTrue('update one by id', Col.UpdateOne('{"_id":"a"}',
        '{"$inc":{"age":5},"$set":{"profile.city":"Z"},' +
        '"$push":{"tags":"w"}}'));
      AssertEquals('old age index removed', Int32(0),
        Int32(Col.Count('{"age":20}')));
      AssertEquals('new age indexed', Int32(1),
        Int32(Col.Count('{"age":25}')));
      AssertEquals('old nested city removed', Int32(0),
        Int32(Col.Count('{"profile.city":"A"}')));
      AssertEquals('new nested city indexed', Int32(1),
        Int32(Col.Count('{"profile.city":"Z"}')));
      AssertEquals('pushed tag indexed', Int32(1),
        Int32(Col.Count('{"tags":"w"}')));

      // UpdateMany over the empty filter uses the single-pass parsed docs.
      AssertEquals('update many all', Int32(2),
        Int32(Col.UpdateMany('{}', '{"$inc":{"age":1}}')));
      AssertEquals('incremented a indexed', Int32(1),
        Int32(Col.Count('{"age":26}')));
      AssertEquals('incremented b indexed', Int32(1),
        Int32(Col.Count('{"age":31}')));

      AssertEquals('delete many filtered', Int32(2),
        Int32(Col.DeleteMany('{"age":{"$gte":26}}')));
      AssertEquals('collection empty after deletes', Int32(0),
        Int32(Col.Count('{}')));
      AssertFalse('deleted doc not found', Col.FindOne('{"_id":"a"}', Raw));
      Tx.Commit();
    finally
      Tx.Rollback();
    end;
  finally
    Db.Close();
  end;
end;

initialization
  RegisterTest(TSuzuneQueryTest);

end.
