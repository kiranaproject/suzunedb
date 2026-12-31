unit Suzune.Polish.Test;

// Tests for Milestone 5 document query polish: $regex, $elemMatch, $all,
// $type, projection through array elements, and aggregation pipelines.

interface

uses
  SysUtils, Json.Types, Json.Reader, blaise.testing,
  Suzune.Types, Suzune.Errors, Suzune.Database, Suzune.Catalog,
  Suzune.Filter, Suzune.Collection;

type
  TSuzunePolishTest = class(TTestCase)
  private
    FPath: string;
    FWalPath: string;
    procedure DeleteDatabaseFiles();
  protected
    procedure SetUp(); override;
    procedure TearDown(); override;
  published
    procedure TestRegexElemMatchAllType();
    procedure TestFilterOperatorsOnCollection();
    procedure TestArrayProjection();
    procedure TestAggregationStages();
    procedure TestAggregationExpressions();
    procedure TestAggregationErrors();
  end;

implementation

function DocHasField(const ADocJSON, AField: string): Boolean;
var
  Parsed: TJSONData;
begin
  Parsed := GetJSON(ADocJSON);
  Result := TJSONObject(Parsed).FindPath(AField) <> nil;
end;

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

function FilterRaises(const ADocJSON, AFilterJSON: string): Boolean;
begin
  try
    MatchesFilterJSON(ADocJSON, AFilterJSON);
    Result := False;
  except
    on E: ESuzuneError do
      Result := True;
  end;
end;

function AggRaises(ACol: TSuzuneCollection; const APipeline: string): Boolean;
begin
  try
    ACol.Aggregate(APipeline);
    Result := False;
  except
    on E: ESuzuneError do
      Result := True;
  end;
end;

procedure TSuzunePolishTest.SetUp();
begin
  FPath := GetCurrentDir() + DirectorySeparator + 'suzune_polish_test_' +
    IntToStr(GetProcessID()) + '.db';
  FWalPath := FPath + '-wal';
  DeleteDatabaseFiles();
end;

procedure TSuzunePolishTest.TearDown();
begin
  DeleteDatabaseFiles();
end;

procedure TSuzunePolishTest.DeleteDatabaseFiles();
begin
  if FileExists(FPath) then
    DeleteFile(FPath);
  if FileExists(FWalPath) then
    DeleteFile(FWalPath);
end;

procedure TSuzunePolishTest.TestRegexElemMatchAllType();
const
  Doc = '{"name":"Ada Lovelace","age":36,"score":3.5,"active":true,' +
        '"tags":["blue","red"],"nums":[1,2,3,4],' +
        '"items":[{"name":"pen","qty":2},{"name":"book","qty":5},' +
        '{"name":"lamp"}],"nothing":null}';
begin
  // $regex and $options
  AssertTrue('regex anchored start', MatchesFilterJSON(Doc,
    '{"name":{"$regex":"^Ada"}}'));
  AssertFalse('regex case sensitive', MatchesFilterJSON(Doc,
    '{"name":{"$regex":"^ada"}}'));
  AssertTrue('regex ignore case option', MatchesFilterJSON(Doc,
    '{"name":{"$regex":"^ada","$options":"i"}}'));
  AssertTrue('regex options before pattern', MatchesFilterJSON(Doc,
    '{"name":{"$options":"i","$regex":"^ada"}}'));
  AssertTrue('regex end anchor', MatchesFilterJSON(Doc,
    '{"name":{"$regex":"Lovelace$"}}'));
  AssertTrue('regex matches array element', MatchesFilterJSON(Doc,
    '{"tags":{"$regex":"^re"}}'));
  AssertFalse('regex does not match numbers', MatchesFilterJSON(Doc,
    '{"nums":{"$regex":"2"}}'));
  AssertFalse('regex on missing field', MatchesFilterJSON(Doc,
    '{"missing":{"$regex":"."}}'));
  AssertTrue('$not $regex', MatchesFilterJSON(Doc,
    '{"name":{"$not":{"$regex":"^Bob"}}}'));
  AssertTrue('regex empty pattern matches strings', MatchesFilterJSON(Doc,
    '{"name":{"$regex":""}}'));
  AssertTrue('regex multiline option', MatchesFilterJSON('{"s":"a\nb"}',
    '{"s":{"$regex":"^b","$options":"m"}}'));
  AssertTrue('regex dot-all option', MatchesFilterJSON('{"s":"a\nb"}',
    '{"s":{"$regex":"a.b","$options":"s"}}'));
  AssertFalse('regex dot does not match newline by default',
    MatchesFilterJSON('{"s":"a\nb"}', '{"s":{"$regex":"a.b"}}'));
  AssertTrue('invalid regex raises', FilterRaises(Doc,
    '{"name":{"$regex":"("}}'));
  AssertTrue('$options alone raises', FilterRaises(Doc,
    '{"name":{"$options":"i"}}'));
  AssertTrue('unknown regex option raises', FilterRaises(Doc,
    '{"name":{"$regex":"a","$options":"z"}}'));
  AssertTrue('non-string regex pattern raises', FilterRaises(Doc,
    '{"name":{"$regex":123}}'));

  // $elemMatch
  AssertTrue('elemMatch scalar comparison', MatchesFilterJSON(Doc,
    '{"nums":{"$elemMatch":{"$gt":3}}}'));
  AssertFalse('elemMatch scalar comparison fails', MatchesFilterJSON(Doc,
    '{"nums":{"$elemMatch":{"$gt":10}}}'));
  AssertTrue('elemMatch object field filter', MatchesFilterJSON(Doc,
    '{"items":{"$elemMatch":{"name":"book","qty":5}}}'));
  AssertFalse('elemMatch requires one element to match all', MatchesFilterJSON(
    Doc, '{"items":{"$elemMatch":{"name":"book","qty":2}}}'));
  AssertTrue('elemMatch operator on object field', MatchesFilterJSON(Doc,
    '{"items":{"$elemMatch":{"qty":{"$gt":4}}}}'));
  AssertFalse('elemMatch non-array field', MatchesFilterJSON(Doc,
    '{"name":{"$elemMatch":{"$gt":"A"}}}'));
  AssertFalse('elemMatch missing field', MatchesFilterJSON(Doc,
    '{"missing":{"$elemMatch":{"$gt":1}}}'));
  AssertTrue('$not $elemMatch', MatchesFilterJSON(Doc,
    '{"items":{"$not":{"$elemMatch":{"name":"missing"}}}}'));
  AssertTrue('empty elemMatch matches non-empty array', MatchesFilterJSON(Doc,
    '{"tags":{"$elemMatch":{}}}'));
  AssertFalse('empty elemMatch does not match empty array',
    MatchesFilterJSON('{"tags":[]}', '{"tags":{"$elemMatch":{}}}'));
  AssertTrue('elemMatch requires object operand', FilterRaises(Doc,
    '{"items":{"$elemMatch":1}}'));

  // $all
  AssertTrue('all order independent', MatchesFilterJSON(Doc,
    '{"tags":{"$all":["red","blue"]}}'));
  AssertFalse('all missing member', MatchesFilterJSON(Doc,
    '{"tags":{"$all":["blue","green"]}}'));
  AssertFalse('empty all matches nothing', MatchesFilterJSON(Doc,
    '{"tags":{"$all":[]}}'));
  AssertFalse('all on missing field', MatchesFilterJSON(Doc,
    '{"missing":{"$all":["x"]}}'));
  AssertTrue('all on scalar field', MatchesFilterJSON(Doc,
    '{"name":{"$all":["Ada Lovelace"]}}'));
  AssertTrue('all object equality', MatchesFilterJSON(Doc,
    '{"items":{"$all":[{"name":"pen","qty":2}]}}'));
  AssertTrue('all with elemMatch', MatchesFilterJSON(Doc,
    '{"items":{"$all":[{"$elemMatch":{"name":"pen","qty":{"$gt":1}}},' +
    '{"$elemMatch":{"name":"book"}}]}}'));
  AssertFalse('all with elemMatch failure', MatchesFilterJSON(Doc,
    '{"items":{"$all":[{"$elemMatch":{"name":"pen","qty":{"$gt":10}}}]}}'));
  AssertTrue('all treats object with extra key as a value', MatchesFilterJSON(
    '{"objs":[{"$elemMatch":1,"x":2}]}',
    '{"objs":{"$all":[{"$elemMatch":1,"x":2}]}}'));
  AssertTrue('all requires array operand', FilterRaises(Doc,
    '{"tags":{"$all":"blue"}}'));

  // $type
  AssertTrue('type number', MatchesFilterJSON(Doc,
    '{"age":{"$type":"number"}}'));
  AssertTrue('type int', MatchesFilterJSON(Doc, '{"age":{"$type":"int"}}'));
  AssertTrue('type integer alias', MatchesFilterJSON(Doc,
    '{"age":{"$type":"integer"}}'));
  AssertFalse('type double on int', MatchesFilterJSON(Doc,
    '{"age":{"$type":"double"}}'));
  AssertTrue('type double', MatchesFilterJSON(Doc,
    '{"score":{"$type":"double"}}'));
  AssertTrue('type float alias', MatchesFilterJSON(Doc,
    '{"score":{"$type":"float"}}'));
  AssertTrue('type string', MatchesFilterJSON(Doc,
    '{"name":{"$type":"string"}}'));
  AssertTrue('type bool', MatchesFilterJSON(Doc,
    '{"active":{"$type":"boolean"}}'));
  AssertTrue('type null', MatchesFilterJSON(Doc,
    '{"nothing":{"$type":"null"}}'));
  AssertFalse('type null on missing', MatchesFilterJSON(Doc,
    '{"missing":{"$type":"null"}}'));
  AssertTrue('type array', MatchesFilterJSON(Doc,
    '{"tags":{"$type":"array"}}'));
  AssertTrue('type string in array', MatchesFilterJSON(Doc,
    '{"tags":{"$type":"string"}}'));
  AssertTrue('type object in array', MatchesFilterJSON(Doc,
    '{"items":{"$type":"object"}}'));
  AssertTrue('type numeric code int', MatchesFilterJSON(Doc,
    '{"age":{"$type":16}}'));
  AssertTrue('type numeric code double', MatchesFilterJSON(Doc,
    '{"score":{"$type":1}}'));
  AssertFalse('type numeric code mismatch', MatchesFilterJSON(Doc,
    '{"age":{"$type":1}}'));
  AssertTrue('type list of alternatives', MatchesFilterJSON(Doc,
    '{"active":{"$type":["int","bool"]}}'));
  AssertTrue('unsupported type name raises', FilterRaises(Doc,
    '{"age":{"$type":"date"}}'));
  AssertTrue('unsupported type code raises', FilterRaises(Doc,
    '{"age":{"$type":99}}'));
  AssertTrue('type requires name, code or array', FilterRaises(Doc,
    '{"age":{"$type":true}}'));
end;

procedure TSuzunePolishTest.TestFilterOperatorsOnCollection();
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
      Def := Cat.CreateCollection('people');
      Col := TSuzuneCollection.Create(Tx, Cat, Def);
      Col.InsertOne('{"_id":"a","name":"Ada","age":36,' +
        '"tags":["blue","red"],"items":[{"name":"pen","qty":2}]}');
      Col.InsertOne('{"_id":"b","name":"Bob","age":25,' +
        '"tags":["red"],"items":[{"name":"book","qty":5}]}');
      Col.InsertOne('{"_id":"c","name":"Cy","age":40,' +
        '"tags":["green"]}');
      Col.CreateIndex('name_idx', 'name');
      Col.CreateIndex('tags_idx', 'tags');

      Cursor := Col.Find('{"name":{"$regex":"^[AB]"}}');
      AssertEquals('regex collection matches', 'a,b', IdList(Cursor));
      AssertEquals('regex does not use index', '', Col.LastIndexUsed());

      Cursor := Col.Find('{"items":{"$elemMatch":{"qty":{"$gte":5}}}}');
      AssertEquals('elemMatch collection matches', 'b', IdList(Cursor));

      Cursor := Col.Find('{"tags":{"$all":["blue","red"]}}');
      AssertEquals('all collection matches', 'a', IdList(Cursor));

      Cursor := Col.Find('{"age":{"$type":"double"}}');
      AssertEquals('type collection matches none', '', IdList(Cursor));

      Cursor := Col.Find('{"age":{"$type":"int"}}');
      AssertEquals('type collection matches all', 'a,b,c', IdList(Cursor));

      Tx.Commit();
    finally
      Tx.Rollback();
    end;
  finally
    Db.Close();
  end;
end;

procedure TSuzunePolishTest.TestArrayProjection();
var
  Db: TSuzuneDatabase;
  Tx: TSuzuneTransaction;
  Cat: TSuzuneCatalog;
  Col: TSuzuneCollection;
  Def: TTableDef;
  Cursor: TSuzuneDocumentCursor;
  DocJSON: string;
begin
  Db := TSuzuneDatabase.Create(FPath);
  try
    Tx := Db.BeginWrite();
    try
      Cat := TSuzuneCatalog.Create(Tx);
      Def := Cat.CreateCollection('arrdocs');
      Col := TSuzuneCollection.Create(Tx, Cat, Def);
      Col.InsertOne('{"_id":"a","name":"Ada",' +
        '"items":[{"name":"pen","qty":2,"tags":["x","y"]},' +
        '{"name":"book","qty":5,"tags":["z"]},{"qty":7}],' +
        '"tags":["red","blue"]}');
      Col.InsertOne('{"_id":"b","name":"Bob","items":[],"tags":[]}');
      Col.InsertOne('{"_id":"c","name":"Cy",' +
        '"items":[{"name":"lamp","qty":1}]}');
      Col.InsertOne('{"_id":"d","name":"Dee","tags":["t"]}');
      Col.InsertOne('{"_id":"e","name":"Eve","nums":[1,2,3]}');
      Col.InsertOne('{"_id":"f","name":"Fay",' +
        '"items":[{"meta":{"sku":"s1","color":"red"},"name":"n"}]}');

      // Inclusion walks arrays and keeps object positions.
      Cursor := Col.Find('{"_id":"a"}').Project('{"items.name":1}');
      DocJSON := Cursor.Item(0);
      AssertEquals('array include projects each object',
        '[{"name":"pen"},{"name":"book"},{}]', DocRaw(DocJSON, 'items'));
      AssertTrue('array include keeps _id', DocHasField(DocJSON, '_id'));
      AssertFalse('array include drops unlisted element fields',
        DocHasField(DocJSON, 'items[0].qty'));
      AssertTrue('array include keeps empty object element',
        DocHasField(DocJSON, 'items[2]'));
      AssertEquals('array include empty object element', '{}',
        DocRaw(DocJSON, 'items[2]'));

      // Multiple paths through the same array merge per element.
      Cursor := Col.Find('{"_id":"a"}').Project(
        '{"_id":0,"items.name":1,"items.qty":1}');
      DocJSON := Cursor.Item(0);
      AssertFalse('array include can drop _id', DocHasField(DocJSON, '_id'));
      AssertEquals('array include merges paths',
        '[{"name":"pen","qty":2},{"name":"book","qty":5},{"qty":7}]',
        DocRaw(DocJSON, 'items'));

      // Whole array inclusion and nested fields.
      Cursor := Col.Find('{"_id":"a"}').Project('{"items":1}');
      DocJSON := Cursor.Item(0);
      AssertEquals('whole array include',
        '[{"name":"pen","qty":2,"tags":["x","y"]},' +
        '{"name":"book","qty":5,"tags":["z"]},{"qty":7}]',
        DocRaw(DocJSON, 'items'));

      Cursor := Col.Find('{"_id":"f"}').Project('{"items.meta.sku":1}');
      DocJSON := Cursor.Item(0);
      AssertEquals('nested array include',
        '[{"meta":{"sku":"s1"}}]', DocRaw(DocJSON, 'items'));

      Cursor := Col.Find('{"_id":"c"}').Project('{"items.tags":1}');
      DocJSON := Cursor.Item(0);
      AssertEquals('array include missing subfield keeps object', '[{}]',
        DocRaw(DocJSON, 'items'));

      // Empty arrays and missing arrays behave differently.
      Cursor := Col.Find('{"_id":"b"}').Project('{"items.name":1}');
      DocJSON := Cursor.Item(0);
      AssertEquals('empty array include stays empty array', '[]',
        DocRaw(DocJSON, 'items'));

      Cursor := Col.Find('{"_id":"d"}').Project('{"items.name":1}');
      DocJSON := Cursor.Item(0);
      AssertFalse('missing array stays absent', DocHasField(DocJSON, 'items'));

      // Scalar array elements are dropped when walking into them, but an
      // empty array is still kept.
      Cursor := Col.Find('{"_id":"e"}').Project('{"nums.x":1}');
      DocJSON := Cursor.Item(0);
      AssertEquals('array include drops scalar elements', '[]',
        DocRaw(DocJSON, 'nums'));

      // Exclusion walks arrays as well.
      Cursor := Col.Find('{"_id":"a"}').Project(
        '{"items.qty":0,"items.tags":0}');
      DocJSON := Cursor.Item(0);
      AssertEquals('array exclude removes fields per element',
        '[{"name":"pen"},{"name":"book"},{}]', DocRaw(DocJSON, 'items'));
      AssertTrue('array exclude keeps top-level field',
        DocHasField(DocJSON, 'tags'));
      AssertTrue('array exclude keeps _id', DocHasField(DocJSON, '_id'));

      Cursor := Col.Find('{"_id":"a"}').Project(
        '{"_id":0,"tags":0,"items":0}');
      DocJSON := Cursor.Item(0);
      AssertFalse('exclude removes whole array', DocHasField(DocJSON, 'items'));
      AssertFalse('exclude removes tags', DocHasField(DocJSON, 'tags'));
      AssertFalse('exclude removes _id', DocHasField(DocJSON, '_id'));
      AssertEquals('exclude keeps name', 'Ada', DocFieldString(DocJSON, 'name'));

      Cursor := Col.Find('{"_id":"e"}').Project('{"nums.x":0}');
      DocJSON := Cursor.Item(0);
      AssertEquals('array exclude leaves scalars untouched', '[1,2,3]',
        DocRaw(DocJSON, 'nums'));

      Cursor := Col.Find('{"_id":"d"}').Project('{"items.name":0}');
      DocJSON := Cursor.Item(0);
      AssertFalse('exclude through missing array is a no-op',
        DocHasField(DocJSON, 'items'));

      Tx.Commit();
    finally
      Tx.Rollback();
    end;
  finally
    Db.Close();
  end;
end;

procedure TSuzunePolishTest.TestAggregationStages();
var
  Db: TSuzuneDatabase;
  Tx: TSuzuneTransaction;
  Cat: TSuzuneCatalog;
  Col: TSuzuneCollection;
  Def: TTableDef;
  Cursor: TSuzuneDocumentCursor;
  DocJSON: string;
begin
  Db := TSuzuneDatabase.Create(FPath);
  try
    Tx := Db.BeginWrite();
    try
      Cat := TSuzuneCatalog.Create(Tx);
      Def := Cat.CreateCollection('orders');
      Col := TSuzuneCollection.Create(Tx, Cat, Def);
      Col.InsertOne('{"_id":"o1","customer":"Ada","region":"EU",' +
        '"status":"paid","amount":10,"tags":["a","b"],' +
        '"items":[{"sku":"x","qty":2},{"sku":"y","qty":1}]}');
      Col.InsertOne('{"_id":"o2","customer":"Bob","region":"US",' +
        '"status":"paid","amount":25.5,"tags":["b"],' +
        '"items":[{"sku":"x","qty":4}]}');
      Col.InsertOne('{"_id":"o3","customer":"Ada","region":"EU",' +
        '"status":"open","amount":5,"tags":[],"items":[]}');
      Col.InsertOne('{"_id":"o4","customer":"Cy","region":"US",' +
        '"status":"paid","amount":7,"tags":["c"],' +
        '"items":[{"sku":"z","qty":3}]}');
      Col.InsertOne('{"_id":"o5","customer":"Dee","region":"EU",' +
        '"status":"paid","tags":["a"]}');
      Col.CreateIndex('status_idx', 'status');

      // A leading $match uses the normal index planner.
      Cursor := Col.Aggregate('[{"$match":{"status":"paid"}}]');
      AssertEquals('leading match uses index', 'status_idx',
        Col.LastIndexUsed());
      AssertEquals('leading match result', 'o1,o2,o4,o5', IdList(Cursor));

      Cursor := Col.Aggregate('[]');
      AssertEquals('empty pipeline returns all documents',
        'o1,o2,o3,o4,o5', IdList(Cursor));
      AssertEquals('empty pipeline scans', '', Col.LastIndexUsed());

      // $match + $sort + $skip + $limit.
      Cursor := Col.Aggregate('[{"$match":{"status":"paid"}},' +
        '{"$sort":{"amount":-1}},{"$skip":1},{"$limit":2}]');
      AssertEquals('pipeline match sort skip limit', 'o1,o4', IdList(Cursor));

      // $project with inclusion, exclusion, computed fields and paths.
      Cursor := Col.Aggregate('[{"$match":{"_id":"o1"}},' +
        '{"$project":{"_id":0,"customer":1,"items.sku":1,' +
        '"total":{"$multiply":["$amount",2]},' +
        '"label":{"$concat":["$customer","-","$status"]}}}]');
      DocJSON := Cursor.Item(0);
      AssertEquals('project computed total', '20', DocRaw(DocJSON, 'total'));
      AssertEquals('project computed label', 'Ada-paid',
        DocFieldString(DocJSON, 'label'));
      AssertEquals('project included array field',
        '[{"sku":"x"},{"sku":"y"}]', DocRaw(DocJSON, 'items'));
      AssertFalse('project drops _id', DocHasField(DocJSON, '_id'));
      AssertFalse('project drops unlisted field',
        DocHasField(DocJSON, 'status'));

      Cursor := Col.Aggregate('[{"$match":{"_id":"o1"}},' +
        '{"$project":{"total":{"$add":["$amount",1]}}}]');
      DocJSON := Cursor.Item(0);
      AssertEquals('computed project keeps _id by default', 'o1',
        DocFieldString(DocJSON, '_id'));
      AssertEquals('project computed total default _id', '11',
        DocRaw(DocJSON, 'total'));

      Cursor := Col.Aggregate('[{"$match":{"_id":"o5"}},' +
        '{"$project":{"_id":0,"amount":{"$ifNull":["$amount",0]}}}]');
      DocJSON := Cursor.Item(0);
      AssertEquals('project $ifNull fallback', '0',
        DocRaw(DocJSON, 'amount'));

      Cursor := Col.Aggregate('[{"$match":{"_id":"o1"}},' +
        '{"$project":{"items":0,"tags":0}}]');
      DocJSON := Cursor.Item(0);
      AssertFalse('project exclusion removes items',
        DocHasField(DocJSON, 'items'));
      AssertFalse('project exclusion removes tags',
        DocHasField(DocJSON, 'tags'));
      AssertTrue('project exclusion keeps _id', DocHasField(DocJSON, '_id'));
      AssertTrue('project exclusion keeps customer',
        DocHasField(DocJSON, 'customer'));

      Cursor := Col.Aggregate('[{"$match":{"_id":"o2"}},' +
        '{"$project":{"_id":0,"customer":1,' +
        '"double":{"$multiply":["$amount",2]}}}]');
      DocJSON := Cursor.Item(0);
      AssertEquals('project include with dropped _id', 'Bob',
        DocFieldString(DocJSON, 'customer'));
      AssertEquals('project double float', '51',
        DocRaw(DocJSON, 'double'));
      AssertFalse('project drops _id with computed', DocHasField(DocJSON, '_id'));

      // _id-only projections follow inclusion/exclusion rules.
      Cursor := Col.Aggregate('[{"$match":{"_id":"o1"}},' +
        '{"$project":{"_id":0}}]');
      DocJSON := Cursor.Item(0);
      AssertFalse('_id:0 only suppresses _id', DocHasField(DocJSON, '_id'));
      AssertTrue('_id:0 only keeps other fields',
        DocHasField(DocJSON, 'customer'));
      AssertEquals('_id:0 only keeps amount', '10',
        DocRaw(DocJSON, 'amount'));

      Cursor := Col.Aggregate('[{"$match":{"_id":"o1"}},' +
        '{"$project":{"_id":1}}]');
      DocJSON := Cursor.Item(0);
      AssertEquals('_id:1 only keeps _id', 'o1',
        DocFieldString(DocJSON, '_id'));
      AssertFalse('_id:1 only drops other fields',
        DocHasField(DocJSON, 'customer'));

      // Boolean and non-zero integer flags are include/exclude flags.
      Cursor := Col.Aggregate('[{"$match":{"_id":"o1"}},' +
        '{"$project":{"_id":false,"customer":true,"tags":2}}]');
      DocJSON := Cursor.Item(0);
      AssertEquals('project boolean inclusion', 'Ada',
        DocFieldString(DocJSON, 'customer'));
      AssertEquals('project nonzero integer inclusion', '["a","b"]',
        DocRaw(DocJSON, 'tags'));
      AssertFalse('project false suppresses _id', DocHasField(DocJSON, '_id'));
      AssertFalse('project inclusion drops unlisted field',
        DocHasField(DocJSON, 'amount'));

      Cursor := Col.Aggregate('[{"$match":{"_id":"o1"}},' +
        '{"$project":{"_id":0,"customer":1.5}}]');
      DocJSON := Cursor.Item(0);
      AssertEquals('project non-zero number inclusion', 'Ada',
        DocFieldString(DocJSON, 'customer'));
      AssertFalse('project float flag drops unlisted field',
        DocHasField(DocJSON, 'amount'));

      Cursor := Col.Aggregate('[{"$match":{"_id":"o1"}},' +
        '{"$project":{"customer":false}}]');
      DocJSON := Cursor.Item(0);
      AssertFalse('project false excludes field',
        DocHasField(DocJSON, 'customer'));
      AssertTrue('project exclusion keeps _id', DocHasField(DocJSON, '_id'));
      AssertTrue('project exclusion keeps amount',
        DocHasField(DocJSON, 'amount'));

      // Nested projection specifications (inclusion, exclusion, computed).
      Cursor := Col.Aggregate('[{"$match":{"_id":"o1"}},' +
        '{"$project":{"_id":0,"items":{"sku":1}}}]');
      DocJSON := Cursor.Item(0);
      AssertEquals('nested projection spec over array',
        '[{"sku":"x"},{"sku":"y"}]', DocRaw(DocJSON, 'items'));

      Cursor := Col.Aggregate('[{"$match":{"_id":"o1"}},' +
        '{"$project":{"_id":0,"summary":{"customer":"$customer",' +
        '"amount":"$amount"}}}]');
      DocJSON := Cursor.Item(0);
      AssertEquals('nested projection computes object',
        '{"customer":"Ada","amount":10}', DocRaw(DocJSON, 'summary'));

      Cursor := Col.Aggregate('[{"$match":{"_id":"o1"}},' +
        '{"$project":{"items":{"qty":0}}}]');
      DocJSON := Cursor.Item(0);
      AssertEquals('nested exclusion spec over array',
        '[{"sku":"x"},{"sku":"y"}]', DocRaw(DocJSON, 'items'));
      AssertTrue('nested exclusion keeps other fields',
        DocHasField(DocJSON, 'customer'));

      // $addFields / $set / $unset.
      Cursor := Col.Aggregate('[{"$match":{"_id":"o2"}},' +
        '{"$addFields":{"total":{"$add":["$amount",5]},' +
        '"region":"overwritten","maybe":{"$ifNull":["$missing",null]}}},' +
        '{"$unset":["tags"]}]');
      DocJSON := Cursor.Item(0);
      AssertEquals('addFields total', '30.5', DocRaw(DocJSON, 'total'));
      AssertEquals('addFields overwrite', 'overwritten',
        DocFieldString(DocJSON, 'region'));
      AssertEquals('addFields null', 'null', DocRaw(DocJSON, 'maybe'));
      AssertFalse('unset removes field', DocHasField(DocJSON, 'tags'));
      AssertEquals('addFields keeps _id', 'o2', DocFieldString(DocJSON, '_id'));

      Cursor := Col.Aggregate('[{"$match":{"_id":"o4"}},' +
        '{"$set":{"doubled":{"$multiply":["$amount",2]}}}]');
      DocJSON := Cursor.Item(0);
      AssertEquals('set computes field', '14', DocRaw(DocJSON, 'doubled'));

      Cursor := Col.Aggregate('[{"$match":{"_id":"o1"}},' +
        '{"$unset":["tags","items"]}]');
      DocJSON := Cursor.Item(0);
      AssertFalse('unset array removes tags', DocHasField(DocJSON, 'tags'));
      AssertFalse('unset array removes items', DocHasField(DocJSON, 'items'));
      AssertTrue('unset array keeps customer',
        DocHasField(DocJSON, 'customer'));

      // $unwind: arrays, empty arrays, non-arrays, preservation and index.
      Cursor := Col.Aggregate('[{"$match":{"_id":"o1"}},' +
        '{"$unwind":"$items"}]');
      AssertEquals('unwind array count', Int32(2), Int32(Cursor.Count()));
      DocJSON := Cursor.Item(0);
      AssertEquals('unwind first sku', 'x', DocFieldString(DocJSON, 'items.sku'));
      AssertEquals('unwind keeps other fields', 'Ada',
        DocFieldString(DocJSON, 'customer'));
      AssertEquals('unwind first is same document', 'o1',
        DocFieldString(DocJSON, '_id'));
      DocJSON := Cursor.Item(1);
      AssertEquals('unwind second sku', 'y', DocFieldString(DocJSON, 'items.sku'));

      Cursor := Col.Aggregate('[{"$match":{"_id":"o1"}},' +
        '{"$unwind":{"path":"$items","includeArrayIndex":"pos"}}]');
      AssertEquals('unwind includeArrayIndex count', Int32(2),
        Int32(Cursor.Count()));
      AssertEquals('unwind includeArrayIndex first', '0',
        DocRaw(Cursor.Item(0), 'pos'));
      AssertEquals('unwind includeArrayIndex second', '1',
        DocRaw(Cursor.Item(1), 'pos'));

      Cursor := Col.Aggregate('[{"$match":{"_id":"o3"}},' +
        '{"$unwind":"$items"}]');
      AssertEquals('unwind empty array drops', Int32(0), Int32(Cursor.Count()));

      Cursor := Col.Aggregate('[{"$match":{"_id":"o3"}},' +
        '{"$unwind":{"path":"$items","preserveNullAndEmptyArrays":true,' +
        '"includeArrayIndex":"pos"}}]');
      AssertEquals('unwind preserve empty array count', Int32(1),
        Int32(Cursor.Count()));
      DocJSON := Cursor.Item(0);
      AssertFalse('unwind preserve empty removes field',
        DocHasField(DocJSON, 'items'));
      AssertEquals('unwind preserve empty index null', 'null',
        DocRaw(DocJSON, 'pos'));

      Cursor := Col.Aggregate('[{"$match":{"_id":"o5"}},' +
        '{"$unwind":{"path":"$items","preserveNullAndEmptyArrays":true,' +
        '"includeArrayIndex":"pos"}}]');
      AssertEquals('unwind preserve missing count', Int32(1),
        Int32(Cursor.Count()));
      DocJSON := Cursor.Item(0);
      AssertFalse('unwind preserve missing leaves field absent',
        DocHasField(DocJSON, 'items'));
      AssertEquals('unwind preserve missing index null', 'null',
        DocRaw(DocJSON, 'pos'));

      Cursor := Col.Aggregate('[{"$match":{"_id":"o1"}},' +
        '{"$unwind":{"path":"$customer","includeArrayIndex":"pos"}}]');
      AssertEquals('unwind non-array count', Int32(1), Int32(Cursor.Count()));
      DocJSON := Cursor.Item(0);
      AssertEquals('unwind non-array value preserved', 'Ada',
        DocFieldString(DocJSON, 'customer'));
      AssertEquals('unwind non-array index null', 'null',
        DocRaw(DocJSON, 'pos'));

      // $group with every supported accumulator.
      Cursor := Col.Aggregate('[{"$group":{"_id":"$region",' +
        '"total":{"$sum":"$amount"},"avg":{"$avg":"$amount"},' +
        '"min":{"$min":"$amount"},"max":{"$max":"$amount"},' +
        '"orders":{"$push":"$_id"},"customers":{"$addToSet":"$customer"},' +
        '"first":{"$first":"$_id"},"last":{"$last":"$_id"},' +
        '"n":{"$count":{}}}}]');
      AssertEquals('group count', Int32(2), Int32(Cursor.Count()));
      DocJSON := Cursor.Item(0);
      AssertEquals('group order first is EU', 'EU',
        DocFieldString(DocJSON, '_id'));
      AssertEquals('group EU sum ignores missing', '15',
        DocRaw(DocJSON, 'total'));
      AssertEquals('group EU avg ignores missing', '7.5',
        DocRaw(DocJSON, 'avg'));
      AssertEquals('group EU min', '5', DocRaw(DocJSON, 'min'));
      AssertEquals('group EU max', '10', DocRaw(DocJSON, 'max'));
      AssertEquals('group EU push', '["o1","o3","o5"]',
        DocRaw(DocJSON, 'orders'));
      AssertEquals('group EU addToSet', '["Ada","Dee"]',
        DocRaw(DocJSON, 'customers'));
      AssertEquals('group EU first', 'o1', DocFieldString(DocJSON, 'first'));
      AssertEquals('group EU last', 'o5', DocFieldString(DocJSON, 'last'));
      AssertEquals('group EU count accumulator', '3', DocRaw(DocJSON, 'n'));

      DocJSON := Cursor.Item(1);
      AssertEquals('group order second is US', 'US',
        DocFieldString(DocJSON, '_id'));
      AssertEquals('group US sum', '32.5', DocRaw(DocJSON, 'total'));
      AssertEquals('group US avg', '16.25', DocRaw(DocJSON, 'avg'));
      AssertEquals('group US min', '7', DocRaw(DocJSON, 'min'));
      AssertEquals('group US max', '25.5', DocRaw(DocJSON, 'max'));
      AssertEquals('group US push', '["o2","o4"]', DocRaw(DocJSON, 'orders'));
      AssertEquals('group US addToSet', '["Bob","Cy"]',
        DocRaw(DocJSON, 'customers'));
      AssertEquals('group US first', 'o2', DocFieldString(DocJSON, 'first'));
      AssertEquals('group US last', 'o4', DocFieldString(DocJSON, 'last'));
      AssertEquals('group US count accumulator', '2', DocRaw(DocJSON, 'n'));

      // Composed pipeline: unwind, group, sort.
      Cursor := Col.Aggregate('[{"$unwind":"$items"},' +
        '{"$group":{"_id":"$items.sku","total":{"$sum":"$items.qty"},' +
        '"orders":{"$push":"$_id"}}},{"$sort":{"total":-1}}]');
      AssertEquals('unwind group sort count', Int32(3), Int32(Cursor.Count()));
      AssertEquals('unwind group sort first key', 'x',
        DocFieldString(Cursor.Item(0), '_id'));
      AssertEquals('unwind group sort first total', '6',
        DocRaw(Cursor.Item(0), 'total'));
      AssertEquals('unwind group sort first orders', '["o1","o2"]',
        DocRaw(Cursor.Item(0), 'orders'));
      AssertEquals('unwind group sort second key', 'z',
        DocFieldString(Cursor.Item(1), '_id'));
      AssertEquals('unwind group sort second total', '3',
        DocRaw(Cursor.Item(1), 'total'));
      AssertEquals('unwind group sort third key', 'y',
        DocFieldString(Cursor.Item(2), '_id'));
      AssertEquals('unwind group sort third total', '1',
        DocRaw(Cursor.Item(2), 'total'));

      // Composite _id expression and $sum:1.
      Cursor := Col.Aggregate('[{"$group":{"_id":{"region":"$region",' +
        '"status":"$status"},"n":{"$sum":1}}}]');
      AssertEquals('composite group count', Int32(3), Int32(Cursor.Count()));
      AssertEquals('composite group first region', 'EU',
        DocFieldString(Cursor.Item(0), '_id.region'));
      AssertEquals('composite group first status', 'open',
        DocFieldString(Cursor.Item(0), '_id.status'));
      AssertEquals('composite group first count', '1',
        DocRaw(Cursor.Item(0), 'n'));
      AssertEquals('composite group second count', '2',
        DocRaw(Cursor.Item(1), 'n'));
      AssertEquals('composite group third region', 'US',
        DocFieldString(Cursor.Item(2), '_id.region'));
      AssertEquals('composite group third count', '2',
        DocRaw(Cursor.Item(2), 'n'));

      // Missing _id expression groups into null.
      Cursor := Col.Aggregate('[{"$group":{"_id":"$missing",' +
        '"n":{"$sum":1}}}]');
      AssertEquals('missing group key count', Int32(1), Int32(Cursor.Count()));
      AssertEquals('missing group key is null', 'null',
        DocRaw(Cursor.Item(0), '_id'));
      AssertEquals('missing group key docs', '5', DocRaw(Cursor.Item(0), 'n'));

      // Missing values in accumulators: $push/$addToSet skip, $min/$max
      // ignore, $first/$last yield null, $push keeps explicit nulls.
      Cursor := Col.Aggregate('[{"$group":{"_id":"$region",' +
        '"pushed":{"$push":"$amount"},"uniq":{"$addToSet":"$amount"},' +
        '"lo":{"$min":"$amount"},"hi":{"$max":"$amount"},' +
        '"firstAmount":{"$first":"$amount"}}}]');
      DocJSON := Cursor.Item(0);
      AssertEquals('group push skips missing', '[10,5]',
        DocRaw(DocJSON, 'pushed'));
      AssertEquals('group addToSet skips missing', '[10,5]',
        DocRaw(DocJSON, 'uniq'));
      AssertEquals('group min ignores missing', '5', DocRaw(DocJSON, 'lo'));
      AssertEquals('group max ignores missing', '10', DocRaw(DocJSON, 'hi'));
      AssertEquals('group first present value', '10',
        DocRaw(DocJSON, 'firstAmount'));
      DocJSON := Cursor.Item(1);
      AssertEquals('group US push', '[25.5,7]', DocRaw(DocJSON, 'pushed'));
      AssertEquals('group US addToSet', '[25.5,7]', DocRaw(DocJSON, 'uniq'));

      Cursor := Col.Aggregate('[{"$match":{"_id":"o5"}},' +
        '{"$addFields":{"amount":null}},' +
        '{"$group":{"_id":null,"pushed":{"$push":"$amount"},' +
        '"uniq":{"$addToSet":"$amount"},"lo":{"$min":"$amount"},' +
        '"hi":{"$max":"$amount"},"firstAmount":{"$first":"$amount"}}}]');
      DocJSON := Cursor.Item(0);
      AssertEquals('group push keeps explicit null', '[null]',
        DocRaw(DocJSON, 'pushed'));
      AssertEquals('group addToSet keeps explicit null', '[null]',
        DocRaw(DocJSON, 'uniq'));
      AssertEquals('group min ignores explicit null', 'null',
        DocRaw(DocJSON, 'lo'));
      AssertEquals('group max ignores explicit null', 'null',
        DocRaw(DocJSON, 'hi'));
      AssertEquals('group first explicit null', 'null',
        DocRaw(DocJSON, 'firstAmount'));

      // $count stage, including empty input.
      Cursor := Col.Aggregate('[{"$match":{"region":"EU"}},' +
        '{"$count":"n"}]');
      AssertEquals('count stage count', Int32(1), Int32(Cursor.Count()));
      AssertEquals('count stage value', '3', DocRaw(Cursor.Item(0), 'n'));

      Cursor := Col.Aggregate('[{"$match":{"region":"ZZ"}},' +
        '{"$count":"n"}]');
      AssertEquals('count stage empty input emits nothing', Int32(0),
        Int32(Cursor.Count()));

      Cursor := Col.Aggregate('[{"$match":{"region":"ZZ"}},' +
        '{"$group":{"_id":"$region","n":{"$sum":1}}}]');
      AssertEquals('empty group emits nothing', Int32(0),
        Int32(Cursor.Count()));

      Tx.Commit();
    finally
      Tx.Rollback();
    end;
  finally
    Db.Close();
  end;
end;

procedure TSuzunePolishTest.TestAggregationErrors();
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
      Def := Cat.CreateCollection('errs');
      Col := TSuzuneCollection.Create(Tx, Cat, Def);
      Col.InsertOne('{"_id":"e1","name":"Ada","age":36,"tags":["a"]}');

      AssertTrue('pipeline must be an array', AggRaises(Col, '{}'));
      AssertTrue('unknown stage rejected',
        AggRaises(Col, '[{"$bogus":{}}]'));
      AssertTrue('stage must have one operator',
        AggRaises(Col, '[{"$match":{},"$limit":1}]'));
      AssertTrue('stage must be an object',
        AggRaises(Col, '[1]'));
      AssertTrue('$match needs object', AggRaises(Col, '[{"$match":1}]'));
      AssertTrue('invalid match filter rejected',
        AggRaises(Col, '[{"$match":{"age":{"$bogus":1}}}]'));
      AssertTrue('$project needs object', AggRaises(Col,
        '[{"$project":[]}]'));
      AssertTrue('$project exclusion mixed with computed rejected',
        AggRaises(Col, '[{"$project":{"age":0,' +
        '"x":{"$add":["$age",1]}}}]'));
      AssertTrue('$project unknown expression rejected',
        AggRaises(Col, '[{"$project":{"x":{"$bogus":"$age"}}}]'));
      AssertTrue('$project empty specification rejected',
        AggRaises(Col, '[{"$project":{}}]'));
      AssertTrue('$project empty specification validated on empty input',
        AggRaises(Col, '[{"$match":{"_id":"none"}},{"$project":{}}]'));
      AssertTrue('$project empty nested specification rejected',
        AggRaises(Col, '[{"$project":{"nested":{}}}]'));
      AssertTrue('$project mixes _id inclusion with exclusion',
        AggRaises(Col, '[{"$project":{"_id":1,"age":0}}]'));
      AssertTrue('$project cannot compute inside _id',
        AggRaises(Col, '[{"$project":{"_id":{"x":"$age"}}}]'));
      AssertTrue('$project path collision rejected',
        AggRaises(Col, '[{"$project":{"name":1,"name.first":1}}]'));
      AssertTrue('$project _id path collision rejected',
        AggRaises(Col, '[{"$project":{"_id":1,"_id.x":1}}]'));
      AssertTrue('$project dot notation in nested spec rejected',
        AggRaises(Col, '[{"$project":{"nested":{"a.b":1}}}]'));
      AssertTrue('$addFields needs object',
        AggRaises(Col, '[{"$addFields":[]}]'));
      AssertTrue('$addFields cannot change _id',
        AggRaises(Col, '[{"$addFields":{"_id":"x"}}]'));
      AssertTrue('$unset needs path',
        AggRaises(Col, '[{"$unset":1}]'));
      AssertTrue('$unwind path needs dollar',
        AggRaises(Col, '[{"$unwind":"tags"}]'));
      AssertTrue('$unwind path must exist in options',
        AggRaises(Col, '[{"$unwind":{"includeArrayIndex":"i"}}]'));
      AssertTrue('$group requires _id',
        AggRaises(Col, '[{"$group":{"n":{"$sum":1}}}]'));
      AssertTrue('$group needs object',
        AggRaises(Col, '[{"$group":[]}]'));
      AssertTrue('unknown accumulator rejected',
        AggRaises(Col, '[{"$group":{"_id":null,"n":{"$bogus":1}}}]'));
      AssertTrue('accumulator must have one operator',
        AggRaises(Col, '[{"$group":{"_id":null,' +
        '"n":{"$sum":1,"$avg":1}}}]'));
      AssertTrue('$count accumulator needs object',
        AggRaises(Col, '[{"$group":{"_id":null,"n":{"$count":1}}}]'));
      AssertTrue('$count stage needs name', AggRaises(Col,
        '[{"$count":""}]'));
      AssertTrue('$count stage name cannot contain dot',
        AggRaises(Col, '[{"$count":"a.b"}]'));
      AssertTrue('$skip needs non-negative integer',
        AggRaises(Col, '[{"$skip":-1}]'));
      AssertTrue('$limit needs non-negative integer',
        AggRaises(Col, '[{"$limit":"1"}]'));
      AssertTrue('$limit must be positive',
        AggRaises(Col, '[{"$limit":0}]'));
      AssertTrue('division by zero rejected',
        AggRaises(Col, '[{"$addFields":{"x":{"$divide":["$age",0]}}}]'));
      AssertTrue('bad $cond arity rejected',
        AggRaises(Col, '[{"$addFields":{"x":{"$cond":[true]}}}]'));
      AssertTrue('$concat non-string rejected',
        AggRaises(Col, '[{"$addFields":{"x":{"$concat":["$age"]}}}]'));
      AssertTrue('$arrayElemAt non-array rejected',
        AggRaises(Col, '[{"$addFields":{"x":{"$arrayElemAt":["$age",0]}}}]'));
      AssertTrue('unknown aggregation variable rejected',
        AggRaises(Col, '[{"$addFields":{"x":"$$NOPE"}}]'));

      Tx.Commit();
    finally
      Tx.Rollback();
    end;
  finally
    Db.Close();
  end;
end;

procedure TSuzunePolishTest.TestAggregationExpressions();
var
  Db: TSuzuneDatabase;
  Tx: TSuzuneTransaction;
  Cat: TSuzuneCatalog;
  Col: TSuzuneCollection;
  Def: TTableDef;
  Cursor: TSuzuneDocumentCursor;
  DocJSON: string;
begin
  Db := TSuzuneDatabase.Create(FPath);
  try
    Tx := Db.BeginWrite();
    try
      Cat := TSuzuneCatalog.Create(Tx);
      Def := Cat.CreateCollection('exprs');
      Col := TSuzuneCollection.Create(Tx, Cat, Def);
      Col.InsertOne('{"_id":"x","name":"Ada","amount":10,' +
        '"status":"paid","tags":["a","b"],"nested":{"v":1}}');

      Cursor := Col.Aggregate('[{"$match":{"_id":"x"}},' +
        '{"$project":{"_id":0,' +
        '"sum":{"$add":["$amount",5]},' +
        '"diff":{"$subtract":["$amount",3]},' +
        '"prod":{"$multiply":["$amount",2]},' +
        '"quot":{"$divide":["$amount",4]},' +
        '"mixedAdd":{"$add":[1,2.5]},' +
        '"lit":{"$literal":{"k":1}},' +
        '"cond":{"$cond":[{"$gt":["$amount",5]},"big","small"]},' +
        '"condObj":{"$cond":{"if":{"$lt":["$amount",5]},' +
        '"then":"small","else":"big"}},' +
        '"eq":{"$eq":["$status","paid"]},' +
        '"ne":{"$ne":["$status","open"]},' +
        '"gt":{"$gt":["$amount",5]},' +
        '"gte":{"$gte":["$amount",10]},' +
        '"lt":{"$lt":["$amount",10]},' +
        '"lte":{"$lte":["$amount",10]},' +
        '"andv":{"$and":[true,{"$gt":["$amount",5]}]},' +
        '"orv":{"$or":[false,{"$eq":["$status","paid"]}]},' +
        '"notv":{"$not":[{"$eq":["$status","open"]}]},' +
        '"size":{"$size":"$tags"},' +
        '"firstTag":{"$arrayElemAt":["$tags",0]},' +
        '"lastTag":{"$arrayElemAt":["$tags",-1]},' +
        '"oob":{"$arrayElemAt":["$tags",9]},' +
        '"ifNull":{"$ifNull":["$missing","fallback"]},' +
        '"ifNullPresent":{"$ifNull":["$name","fallback"]},' +
        '"root":"$$ROOT",' +
        '"renamed":"$name",' +
        '"literalStr":"hello",' +
        '"literalNull":null,' +
        '"gone":"$$REMOVE"}}]');
      DocJSON := Cursor.Item(0);
      AssertEquals('expression $add', '15', DocRaw(DocJSON, 'sum'));
      AssertEquals('expression $subtract', '7', DocRaw(DocJSON, 'diff'));
      AssertEquals('expression $multiply', '20', DocRaw(DocJSON, 'prod'));
      AssertEquals('expression $divide', '2.5', DocRaw(DocJSON, 'quot'));
      AssertEquals('expression mixed numeric $add', '3.5',
        DocRaw(DocJSON, 'mixedAdd'));
      AssertEquals('expression $literal object', '{"k":1}',
        DocRaw(DocJSON, 'lit'));
      AssertEquals('expression $cond array', 'big',
        DocFieldString(DocJSON, 'cond'));
      AssertEquals('expression $cond object', 'big',
        DocFieldString(DocJSON, 'condObj'));
      AssertEquals('expression $eq', 'true', DocRaw(DocJSON, 'eq'));
      AssertEquals('expression $ne', 'true', DocRaw(DocJSON, 'ne'));
      AssertEquals('expression $gt', 'true', DocRaw(DocJSON, 'gt'));
      AssertEquals('expression $gte', 'true', DocRaw(DocJSON, 'gte'));
      AssertEquals('expression $lt', 'false', DocRaw(DocJSON, 'lt'));
      AssertEquals('expression $lte', 'true', DocRaw(DocJSON, 'lte'));
      AssertEquals('expression $and', 'true', DocRaw(DocJSON, 'andv'));
      AssertEquals('expression $or', 'true', DocRaw(DocJSON, 'orv'));
      AssertEquals('expression $not', 'true', DocRaw(DocJSON, 'notv'));
      AssertEquals('expression $size', '2', DocRaw(DocJSON, 'size'));
      AssertEquals('expression $arrayElemAt first', 'a',
        DocFieldString(DocJSON, 'firstTag'));
      AssertEquals('expression $arrayElemAt negative', 'b',
        DocFieldString(DocJSON, 'lastTag'));
      AssertFalse('expression $arrayElemAt out of range is missing',
        DocHasField(DocJSON, 'oob'));
      AssertEquals('expression $ifNull fallback', 'fallback',
        DocFieldString(DocJSON, 'ifNull'));
      AssertEquals('expression $ifNull present', 'Ada',
        DocFieldString(DocJSON, 'ifNullPresent'));
      AssertEquals('expression $$ROOT name', 'Ada',
        DocFieldString(DocJSON, 'root.name'));
      AssertEquals('expression $$ROOT nested value', '1',
        DocRaw(DocJSON, 'root.nested.v'));
      AssertEquals('expression field reference rename', 'Ada',
        DocFieldString(DocJSON, 'renamed'));
      AssertEquals('expression string literal', 'hello',
        DocFieldString(DocJSON, 'literalStr'));
      AssertEquals('expression null literal', 'null',
        DocRaw(DocJSON, 'literalNull'));
      AssertFalse('expression $$REMOVE omits field',
        DocHasField(DocJSON, 'gone'));

      Cursor := Col.Aggregate('[{"$match":{"_id":"x"}},' +
        '{"$addFields":{"copy":"$$ROOT","status":"$$REMOVE"}}]');
      DocJSON := Cursor.Item(0);
      AssertEquals('addFields $$ROOT copies document', 'Ada',
        DocFieldString(DocJSON, 'copy.name'));
      AssertEquals('addFields $$ROOT amount', '10',
        DocRaw(DocJSON, 'copy.amount'));
      AssertFalse('addFields $$REMOVE removes field',
        DocHasField(DocJSON, 'status'));

      Tx.Commit();
    finally
      Tx.Rollback();
    end;
  finally
    Db.Close();
  end;
end;

initialization
  RegisterTest(TSuzunePolishTest);

end.
