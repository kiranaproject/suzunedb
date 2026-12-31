unit Suzune.Document.Test;

// Tests for MongoDB-style filters and document collections.

interface

uses
  SysUtils, Json.Types, Json.Reader, blaise.testing,
  Suzune.Types, Suzune.Errors, Suzune.Database, Suzune.Catalog,
  Suzune.Filter, Suzune.Collection;

type
  TSuzuneDocumentTest = class(TTestCase)
  private
    FPath: string;
    FWalPath: string;
    procedure DeleteDatabaseFiles();
  protected
    procedure SetUp(); override;
    procedure TearDown(); override;
  published
    procedure TestFilterOperators();
    procedure TestCollectionCRUD();
    procedure TestCollectionRootSurvivesSplit();
  end;

implementation

procedure TSuzuneDocumentTest.SetUp();
begin
  FPath := GetCurrentDir() + DirectorySeparator + 'suzune_doc_test_' +
    IntToStr(GetProcessID()) + '.db';
  FWalPath := FPath + '-wal';
  DeleteDatabaseFiles();
end;

procedure TSuzuneDocumentTest.TearDown();
begin
  DeleteDatabaseFiles();
end;

procedure TSuzuneDocumentTest.DeleteDatabaseFiles();
begin
  if FileExists(FPath) then
    DeleteFile(FPath);
  if FileExists(FWalPath) then
    DeleteFile(FWalPath);
end;

procedure TSuzuneDocumentTest.TestFilterOperators();
const
  Doc = '{"name":"Ada","age":36,"tags":["blue","red"],' +
        '"address":{"city":"London"},"score":3.5,"active":true}';
begin
  AssertTrue('empty filter', MatchesFilterJSON(Doc, '{}'));
  AssertTrue('implicit equality', MatchesFilterJSON(Doc, '{"name":"Ada"}'));
  AssertFalse('implicit inequality', MatchesFilterJSON(Doc, '{"name":"Bob"}'));
  AssertTrue('$gt', MatchesFilterJSON(Doc, '{"age":{"$gt":30}}'));
  AssertFalse('$lt fails', MatchesFilterJSON(Doc, '{"age":{"$lt":30}}'));
  AssertTrue('$gte and $lte', MatchesFilterJSON(Doc,
    '{"age":{"$gte":36,"$lte":36}}'));
  AssertTrue('$ne', MatchesFilterJSON(Doc, '{"age":{"$ne":30}}'));
  AssertTrue('$in', MatchesFilterJSON(Doc, '{"age":{"$in":[20,36]}}'));
  AssertTrue('$nin', MatchesFilterJSON(Doc, '{"age":{"$nin":[20,30]}}'));
  AssertTrue('array contains scalar', MatchesFilterJSON(Doc,
    '{"tags":"blue"}'));
  AssertTrue('array $in', MatchesFilterJSON(Doc,
    '{"tags":{"$in":["green","red"]}}'));
  AssertTrue('array $size', MatchesFilterJSON(Doc, '{"tags":{"$size":2}}'));
  AssertTrue('array $gt', MatchesFilterJSON(Doc,
    '{"tags":{"$gt":"az"}}'));
  AssertTrue('nested path', MatchesFilterJSON(Doc,
    '{"address.city":"London"}'));
  AssertTrue('$exists false', MatchesFilterJSON(Doc,
    '{"missing":{"$exists":false}}'));
  AssertFalse('$exists true fails', MatchesFilterJSON(Doc,
    '{"missing":{"$exists":true}}'));
  AssertTrue('$and', MatchesFilterJSON(Doc,
    '{"$and":[{"age":36},{"active":true}]}'));
  AssertTrue('$or', MatchesFilterJSON(Doc,
    '{"$or":[{"age":1},{"name":"Ada"}]}'));
  AssertFalse('$or with no match', MatchesFilterJSON(Doc,
    '{"$or":[{"age":1},{"name":"Bob"}]}'));
  AssertTrue('$nor', MatchesFilterJSON(Doc, '{"$nor":[{"name":"Bob"}]}'));
  AssertTrue('$not', MatchesFilterJSON(Doc,
    '{"name":{"$not":{"$eq":"Bob"}}}'));
  AssertTrue('float comparison', MatchesFilterJSON(Doc,
    '{"score":{"$gt":3.0}}'));
  AssertFalse('type mismatch comparison', MatchesFilterJSON(Doc,
    '{"age":{"$gt":"30"}}'));
end;

procedure TSuzuneDocumentTest.TestCollectionCRUD();
var
  Db: TSuzuneDatabase;
  Tx: TSuzuneTransaction;
  Cat: TSuzuneCatalog;
  Col: TSuzuneCollection;
  Def: TTableDef;
  Cursor: TSuzuneDocumentCursor;
  DocJSON: string;
  Parsed: TJSONData;
  Obj: TJSONObject;
  IdVal: Int64;
  Caught: Boolean;
begin
  Db := TSuzuneDatabase.Create(FPath);
  try
    Tx := Db.BeginWrite();
    try
      Cat := TSuzuneCatalog.Create(Tx);
      Def := Cat.CreateCollection('users');
      Col := TSuzuneCollection.Create(Tx, Cat, Def);

      Col.InsertOne('{"_id":"u1","name":"Ada","age":36,' +
        '"tags":["admin","dev"]}');
      DocJSON := Col.InsertOne('{"name":"Bob","age":25,' +
        '"tags":["user"],"temp":"x"}');
      Col.InsertOne('{"_id":"u3","name":"Cy","age":40,' +
        '"address":{"city":"Paris"}}');

      Parsed := GetJSON(DocJSON);
      Obj := TJSONObject(Parsed);
      AssertTrue('auto _id was added', Obj.Contains('_id'));
      IdVal := Obj.Integers['_id'];
      AssertTrue('auto _id is positive', IdVal > 0);

      AssertEquals('count all', Int32(3), Int32(Col.Count('{}')));
      AssertEquals('age filter', Int32(2),
        Int32(Col.Count('{"age":{"$gte":36}}')));
      AssertEquals('nested filter', Int32(1),
        Int32(Col.Count('{"address.city":"Paris"}')));
      AssertEquals('array filter', Int32(1),
        Int32(Col.Count('{"tags":"admin"}')));

      AssertTrue('findOne Bob', Col.FindOne('{"name":"Bob"}', DocJSON));
      Parsed := GetJSON(DocJSON);
      Obj := TJSONObject(Parsed);
      AssertEquals('Bob age', Int64(25), Obj.Integers['age']);

      Cursor := Col.Find('{"age":{"$gt":24}}');
      try
        AssertEquals('cursor count', Int32(3), Int32(Cursor.Count()));
        AssertTrue('cursor first next', Cursor.Next(DocJSON));
        AssertTrue('cursor second next', Cursor.Next(DocJSON));
        AssertTrue('cursor third next', Cursor.Next(DocJSON));
        AssertFalse('cursor ends', Cursor.Next(DocJSON));
      finally
        Cursor := nil;
      end;

      AssertTrue('update Ada', Col.UpdateOne('{"_id":"u1"}',
        '{"$set":{"age":37,"address.city":"London"},"$inc":{"visits":1}}'));
      AssertEquals('Ada updated age', Int32(1),
        Int32(Col.Count('{"_id":"u1","age":37,"visits":1}')));
      AssertEquals('Ada nested set', Int32(1),
        Int32(Col.Count('{"_id":"u1","address.city":"London"}')));

      AssertEquals('update many users', Int32(1),
        Int32(Col.UpdateMany('{"tags":"user"}',
        '{"$inc":{"age":1},"$push":{"tags":"member"},"$unset":{"temp":""}}')));
      AssertEquals('Bob updated', Int32(1),
        Int32(Col.Count('{"name":"Bob","age":26,"tags":"member"}')));
      AssertEquals('Bob temp unset', Int32(0),
        Int32(Col.Count('{"name":"Bob","temp":{"$exists":true}}')));

      AssertTrue('delete Cy', Col.DeleteOne('{"name":"Cy"}'));
      AssertEquals('count after delete', Int32(2), Int32(Col.Count('{}')));
      AssertFalse('delete missing', Col.DeleteOne('{"name":"Cy"}'));

      Caught := False;
      try
        Col.InsertOne('{"_id":"u1","name":"Duplicate"}');
      except
        Caught := True;
      end;
      AssertTrue('duplicate _id rejected', Caught);

      Caught := False;
      try
        Col.InsertOne('{"_id":42.5,"name":"Fractional"}');
      except
        Caught := True;
      end;
      AssertTrue('fractional _id rejected', Caught);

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
      AssertTrue('collection is catalogued',
        Cat.FindCollection('users', Def));
      Col := TSuzuneCollection.Create(Tx, Cat, Def);
      AssertEquals('count after reopen', Int32(2), Int32(Col.Count('{}')));
      AssertEquals('Ada survives reopen', Int32(1),
        Int32(Col.Count('{"_id":"u1","age":37,"visits":1}')));
      AssertEquals('Bob survives reopen', Int32(1),
        Int32(Col.Count('{"name":"Bob","age":26,"tags":"member"}')));
      Tx.Commit();
    finally
      Tx.Rollback();
    end;
  finally
    Db.Close();
  end;
end;

procedure TSuzuneDocumentTest.TestCollectionRootSurvivesSplit();
const
  DocCount = 400;
var
  Db: TSuzuneDatabase;
  Tx: TSuzuneTransaction;
  Cat: TSuzuneCatalog;
  Col: TSuzuneCollection;
  Def: TTableDef;
  InitialRoot, FinalRoot: TPageNo;
  I: Int;
  Pad, DocJSON: string;
begin
  Pad := '';
  for I := 0 to 119 do
    Pad := Pad + 'x';

  Db := TSuzuneDatabase.Create(FPath);
  try
    Tx := Db.BeginWrite();
    try
      Cat := TSuzuneCatalog.Create(Tx);
      Def := Cat.CreateCollection('bigdocs');
      InitialRoot := Def.RootPage;
      Col := TSuzuneCollection.Create(Tx, Cat, Def);

      for I := 1 to DocCount do
        Col.InsertOne('{"_id":"id' + IntToStr(I) + '","payload":"' +
          Pad + '","n":' + IntToStr(I) + '}');

      Def := Col.Definition();
      FinalRoot := Def.RootPage;
      AssertTrue('collection root changed after splits',
        FinalRoot <> InitialRoot);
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
      AssertTrue('split collection is catalogued',
        Cat.FindCollection('bigdocs', Def));
      AssertEquals('catalog has final root', Int32(FinalRoot),
        Int32(Def.RootPage));
      Col := TSuzuneCollection.Create(Tx, Cat, Def);
      AssertEquals('all documents survive split', Int32(DocCount),
        Int32(Col.Count('{}')));
      AssertTrue('document id200 exists',
        Col.FindOne('{"_id":"id200"}', DocJSON));
      AssertEquals('document number', Int32(1),
        Int32(Col.Count('{"_id":"id200","n":200}')));
      Tx.Commit();
    finally
      Tx.Rollback();
    end;
  finally
    Db.Close();
  end;
end;

initialization
  RegisterTest(TSuzuneDocumentTest);

end.
