unit Suzune.Online.Test;

// Tests for filter-based partial indexes and online/background rebuilds.

interface

uses
  SysUtils, Classes, Json.Types, Json.Reader, blaise.testing,
  Suzune.Types, Suzune.Page, Suzune.Record, Suzune.Errors, Suzune.Database,
  Suzune.Catalog,
  Suzune.Collection, Suzune.Index, Suzune.BTree, Suzune.Rebuild;

type
  TOnlineWriterThread = class(TThread)
  private
    FDb: TSuzuneDatabase;
    FCollection: string;
    FIterations: Int;
  public
    Failed: Boolean;
    ErrorMessage: string;
    constructor Create(ADb: TSuzuneDatabase; const ACollection: string;
      AIterations: Int);
  protected
    procedure Execute(); override;
  end;

  TSuzuneOnlineTest = class(TTestCase)
  private
    FPath: string;
    FWalPath: string;
    procedure DeleteDatabaseFiles();
  protected
    procedure SetUp(); override;
    procedure TearDown(); override;
  published
    procedure TestPartialUniqueIndex();
    procedure TestPartialCompositeAndPlanning();
    procedure TestInvalidPartialFilterOnEmptyCollection();
    procedure TestOnlineRebuildPrimitives();
    procedure TestOnlineRebuildIntegerIds();
    procedure TestOnlineRebuildEmptyCollection();
    procedure TestOnlineRebuildOwnershipToken();
    procedure TestOverlappingRebuildJobs();
    procedure TestOnlineRebuildAbortAndRecovery();
    procedure TestOnlineRebuildFailureCleanup();
    procedure TestOnlineRebuildDropDuringRebuild();
    procedure TestBackgroundIndexRebuild();
    procedure TestBackgroundIndexRebuildCancel();
    procedure TestBackgroundRebuildAbortReportsFailure();
    procedure TestBackgroundDropReportsFailure();
    procedure TestBackgroundJobCloseGuard();
    procedure TestIndexCatalogFormatCompatibility();
  end;

implementation

function Pad2(AValue: Int): string;
begin
  if AValue < 10 then
    Result := '0' + IntToStr(AValue)
  else
    Result := IntToStr(AValue);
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

function GetIndexDef(ADb: TSuzuneDatabase; const ACollection,
  AIndex: string; out ADef: TIndexDef): Boolean;
var
  Tx: TSuzuneTransaction;
  Cat: TSuzuneCatalog;
  CollDef: TTableDef;
  Col: TSuzuneCollection;
  Defs: TIndexDefArray;
  I: Int;
begin
  Result := False;
  Tx := ADb.BeginRead();
  try
    Cat := TSuzuneCatalog.Create(Tx);
    if not Cat.FindCollection(ACollection, CollDef) then Exit;
    Col := TSuzuneCollection.Create(Tx, Cat, CollDef);
    Defs := Col.IndexDefinitions();
    for I := 0 to High(Defs) do
      if Defs[I].Name = AIndex then
      begin
        ADef := Defs[I];
        Result := True;
        Exit;
      end;
  finally
    Tx.Rollback();
  end;
end;

// Build an index tree whose numeric keys use the legacy Float64 encoding.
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

{ ---- writer thread ------------------------------------------------------- }

constructor TOnlineWriterThread.Create(ADb: TSuzuneDatabase;
  const ACollection: string; AIterations: Int);
begin
  inherited Create(True);
  FDb := ADb;
  FCollection := ACollection;
  FIterations := AIterations;
  Failed := False;
  ErrorMessage := '';
end;

procedure TOnlineWriterThread.Execute();
var
  I: Int;
  Tx: TSuzuneTransaction;
  Cat: TSuzuneCatalog;
  Def: TTableDef;
  Col: TSuzuneCollection;
  Id: string;
begin
  try
    for I := 1 to FIterations do
    begin
      Tx := FDb.BeginWrite();
      try
        Cat := TSuzuneCatalog.Create(Tx);
        if not Cat.FindCollection(FCollection, Def) then
          raise ESuzuneError.Create('Writer collection not found');
        Col := TSuzuneCollection.Create(Tx, Cat, Def);
        Id := 'd' + Pad2(I);
        // Toggle tag as well as changing n so the partial unique index sees
        // membership transitions while its shadow rebuild is in progress.
        if not Col.UpdateOne('{"_id":"' + Id + '"}',
          '{"$set":{"n":' + IntToStr(1000 + I) + ',"tag":"' +
          IntToStr((I + 1) mod 2) + '"}}') then
          raise ESuzuneError.Create('Writer target missing: ' + Id);
        Tx.Commit();
      finally
        Tx.Rollback();
      end;
    end;
  except
    on E: Exception do
    begin
      Failed := True;
      ErrorMessage := E.Message;
    end;
  end;
end;

{ ---- test fixture -------------------------------------------------------- }

procedure TSuzuneOnlineTest.SetUp();
begin
  FPath := GetCurrentDir() + DirectorySeparator + 'suzune_online_test_' +
    IntToStr(GetProcessID()) + '.db';
  FWalPath := FPath + '-wal';
  DeleteDatabaseFiles();
end;

procedure TSuzuneOnlineTest.TearDown();
begin
  DeleteDatabaseFiles();
end;

procedure TSuzuneOnlineTest.DeleteDatabaseFiles();
begin
  if FileExists(FPath) then
    DeleteFile(FPath);
  if FileExists(FWalPath) then
    DeleteFile(FWalPath);
end;

{ ---- partial indexes ----------------------------------------------------- }

procedure TSuzuneOnlineTest.TestPartialUniqueIndex();
var
  Db: TSuzuneDatabase;
  Tx: TSuzuneTransaction;
  Cat: TSuzuneCatalog;
  Col: TSuzuneCollection;
  Def: TTableDef;
  IndexDef: TIndexDef;
  Cursor: TSuzuneDocumentCursor;
  Caught: Boolean;
begin
  Db := TSuzuneDatabase.Create(FPath);
  try
    Tx := Db.BeginWrite();
    try
      Cat := TSuzuneCatalog.Create(Tx);
      Def := Cat.CreateCollection('users');
      Col := TSuzuneCollection.Create(Tx, Cat, Def);

      Col.InsertOne('{"_id":"a","email":"x@example.com","active":true,"score":10}');
      Col.InsertOne('{"_id":"b","email":"x@example.com","active":false,"score":20}');
      Col.InsertOne('{"_id":"c","email":"y@example.com","active":true,"score":30}');
      Col.InsertOne('{"_id":"d","email":"x@example.com","active":false,"score":40}');

      IndexDef := Col.CreatePartialUniqueIndex('active_email', 'email',
        '{"active":true}');
      AssertEquals('partial filter stored', '{"active":true}',
        IndexDef.Filter);
      AssertTrue('partial index is unique', IndexDef.Unique);
      AssertFalse('partial index is not sparse', IndexDef.Sparse);
      AssertEquals('partial index exact encoding',
        Int32(IndexEncodingCurrent), Int32(IndexDef.EncodingVersion));

      // Inactive duplicate is outside the partial filter and is allowed.
      Col.InsertOne('{"_id":"e","email":"x@example.com","active":false,"score":50}');

      Caught := False;
      try
        Col.InsertOne('{"_id":"f","email":"x@example.com","active":true,"score":60}');
      except
        on E: ESuzuneDuplicateKeyError do Caught := True;
      end;
      AssertTrue('duplicate inside partial filter rejected', Caught);

      Col.InsertOne('{"_id":"g","email":"z@example.com","active":true,"score":70}');

      AssertEquals('implied equality query count', Int32(1),
        Int32(Col.Count('{"email":"x@example.com","active":true}')));
      AssertEquals('partial index used for implied equality',
        'active_email', Col.LastIndexUsed());

      AssertEquals('unfiltered query scans all x docs', Int32(4),
        Int32(Col.Count('{"email":"x@example.com"}')));
      AssertEquals('partial index not used without filter', '',
        Col.LastIndexUsed());

      AssertEquals('$and implied query count', Int32(1),
        Int32(Col.Count('{"$and":[{"active":true},{"email":"y@example.com"}]}')));
      AssertEquals('$and implied query uses index', 'active_email',
        Col.LastIndexUsed());

      AssertEquals('$in single matching value count', Int32(1),
        Int32(Col.Count('{"active":{"$in":[true]},"email":"y@example.com"}')));
      AssertEquals('$in single matching value uses index', 'active_email',
        Col.LastIndexUsed());

      AssertEquals('$in mixed values query scans', Int32(4),
        Int32(Col.Count('{"active":{"$in":[true,false]},"email":"x@example.com"}')));
      AssertEquals('$in mixed values does not use index', '',
        Col.LastIndexUsed());

      // Moving a document out of the filter removes its unique key.
      AssertTrue('deactivate a', Col.UpdateOne('{"_id":"a"}',
        '{"$set":{"active":false}}'));
      AssertEquals('no active x after deactivation', Int32(0),
        Int32(Col.Count('{"email":"x@example.com","active":true}')));
      AssertEquals('active x query still uses index', 'active_email',
        Col.LastIndexUsed());

      Col.InsertOne('{"_id":"h","email":"x@example.com","active":true,"score":80}');
      AssertEquals('active x after insert', Int32(1),
        Int32(Col.Count('{"email":"x@example.com","active":true}')));

      // Moving an inactive document into the filter must detect a conflict.
      Caught := False;
      try
        Col.UpdateOne('{"_id":"b"}', '{"$set":{"active":true}}');
      except
        on E: ESuzuneDuplicateKeyError do Caught := True;
      end;
      AssertTrue('entering filter duplicate rejected', Caught);
      AssertEquals('b remained inactive', Int32(1),
        Int32(Col.Count('{"_id":"b","active":false}')));

      AssertTrue('delete h', Col.DeleteOne('{"_id":"h"}'));
      AssertTrue('activate b', Col.UpdateOne('{"_id":"b"}',
        '{"$set":{"active":true}}'));
      Cursor := Col.Find('{"email":"x@example.com","active":true}');
      AssertEquals('active x is b', 'b', IdList(Cursor));

      AssertTrue('change c email', Col.UpdateOne('{"_id":"c"}',
        '{"$set":{"email":"y2@example.com"}}'));
      AssertEquals('old active email removed', Int32(0),
        Int32(Col.Count('{"email":"y@example.com","active":true}')));
      AssertEquals('new active email indexed', Int32(1),
        Int32(Col.Count('{"email":"y2@example.com","active":true}')));

      // A batch that moves multiple documents into the filter must reject
      // collisions before writing anything.
      Caught := False;
      try
        Col.UpdateMany('{"email":"x@example.com","active":false}',
          '{"$set":{"active":true}}');
      except
        on E: ESuzuneDuplicateKeyError do Caught := True;
      end;
      AssertTrue('batch entering filter duplicates rejected', Caught);
      AssertEquals('batch left inactive x docs intact', Int32(3),
        Int32(Col.Count('{"email":"x@example.com","active":false}')));

      // A batch that moves distinct documents into the filter is indexed.
      Col.InsertOne('{"_id":"i","email":"p@example.com","active":false,"score":90}');
      Col.InsertOne('{"_id":"j","email":"q@example.com","active":false,"score":100}');
      AssertEquals('batch activate distinct docs', Int32(2),
        Int32(Col.UpdateMany('{"$or":[{"email":"p@example.com"},' +
          '{"email":"q@example.com"}]}', '{"$set":{"active":true}}')));
      AssertEquals('batch active p indexed', Int32(1),
        Int32(Col.Count('{"email":"p@example.com","active":true}')));
      AssertEquals('batch active q indexed', Int32(1),
        Int32(Col.Count('{"email":"q@example.com","active":true}')));
      AssertEquals('batch active query uses partial index', 'active_email',
        Col.LastIndexUsed());

      // $unset on the filter field removes a document from the partial
      // index; re-entering the filter later still enforces uniqueness.
      Col.InsertOne('{"_id":"k","email":"k@example.com","active":true,' +
        '"score":110,"tags":["a"]}');
      AssertTrue('unset filter field',
        Col.UpdateOne('{"_id":"k"}', '{"$unset":{"active":1}}'));
      AssertEquals('unset doc leaves partial index', Int32(0),
        Int32(Col.Count('{"email":"k@example.com","active":true}')));
      AssertEquals('unset doc remains stored', Int32(1),
        Int32(Col.Count('{"_id":"k"}')));
      AssertTrue('$inc/$push on inactive doc',
        Col.UpdateOne('{"_id":"k"}',
          '{"$inc":{"score":5},"$push":{"tags":"b"}}'));
      Col.InsertOne('{"_id":"l","email":"k@example.com","active":true,' +
        '"score":1}');
      Caught := False;
      try
        Col.UpdateOne('{"_id":"k"}', '{"$set":{"active":true}}');
      except
        on E: ESuzuneDuplicateKeyError do Caught := True;
      end;
      AssertTrue('re-entering filter checks uniqueness', Caught);
      AssertEquals('conflicting re-entry rolled back', Int32(0),
        Int32(Col.Count('{"_id":"k","active":true}')));
      AssertTrue('move conflicting active doc',
        Col.UpdateOne('{"_id":"l"}', '{"$set":{"email":"l@example.com"}}'));
      AssertTrue('reactivate previously filtered-out doc',
        Col.UpdateOne('{"_id":"k"}', '{"$set":{"active":true}}'));
      AssertEquals('reactivated doc indexed', Int32(1),
        Int32(Col.Count('{"email":"k@example.com","active":true}')));

      Tx.Commit();
    finally
      Tx.Rollback();
    end;
  finally
    Db.Close();
  end;
end;

procedure TSuzuneOnlineTest.TestPartialCompositeAndPlanning();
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
      Def := Cat.CreateCollection('partials');
      Col := TSuzuneCollection.Create(Tx, Cat, Def);

      Col.InsertOne('{"_id":"a","status":"active","dept":"eng","code":"A","v":1}');
      Col.InsertOne('{"_id":"b","status":"active","dept":"ops","code":"A","v":2}');
      Col.InsertOne('{"_id":"c","status":"inactive","dept":"eng","code":"A","v":3}');
      Col.InsertOne('{"_id":"d","status":"inactive","dept":"eng","code":"A","v":4}');

      Caught := False;
      try
        Col.CreatePartialIndex('bad_json', 'v', '{not json');
      except
        on E: Exception do Caught := True;
      end;
      AssertTrue('invalid filter JSON rejected', Caught);

      Caught := False;
      try
        Col.CreatePartialIndex('bad_type', 'v', '[1,2]');
      except
        on E: ESuzuneError do Caught := True;
      end;
      AssertTrue('non-object filter rejected', Caught);
      AssertEquals('failed partial indexes not registered', Int32(0),
        Int32(Length(Col.IndexDefinitions())));

      Caught := False;
      try
        Col.CreatePartialUniqueIndex('dup_active', 'code', '{"status":"active"}');
      except
        on E: ESuzuneDuplicateKeyError do Caught := True;
      end;
      AssertTrue('partial unique build rejects duplicates', Caught);
      AssertEquals('failed unique build not registered', Int32(0),
        Int32(Length(Col.IndexDefinitions())));

      IndexDef := Col.CreateCompositePartialUniqueIndex(
        'active_dept_code', ['dept', 'code'], '{"status":"active"}');
      AssertEquals('composite partial filter', '{"status":"active"}',
        IndexDef.Filter);
      AssertTrue('composite partial unique', IndexDef.Unique);
      AssertEquals('composite partial field count', Int32(2),
        Int32(Length(IndexDef.Fields)));

      Caught := False;
      try
        Col.InsertOne('{"_id":"e","status":"active","dept":"eng","code":"A","v":5}');
      except
        on E: ESuzuneDuplicateKeyError do Caught := True;
      end;
      AssertTrue('composite partial duplicate rejected', Caught);

      Col.InsertOne('{"_id":"f","status":"inactive","dept":"eng","code":"A","v":6}');
      Caught := False;
      try
        Col.InsertOne('{"_id":"g","status":"active","dept":"ops","code":"A","v":7}');
      except
        on E: ESuzuneDuplicateKeyError do Caught := True;
      end;
      AssertTrue('composite partial duplicate ops rejected', Caught);

      AssertEquals('implied composite query count', Int32(1),
        Int32(Col.Count('{"status":"active","dept":"eng","code":"A"}')));
      AssertEquals('implied composite uses partial index',
        'active_dept_code', Col.LastIndexUsed());

      AssertEquals('non-implied composite query scans', Int32(4),
        Int32(Col.Count('{"dept":"eng","code":"A"}')));
      AssertEquals('non-implied composite no index', '',
        Col.LastIndexUsed());

      AssertEquals('$and implied composite count', Int32(1),
        Int32(Col.Count('{"$and":[{"status":"active"},{"dept":"ops"},{"code":"A"}]}')));
      AssertEquals('$and implied composite uses index',
        'active_dept_code', Col.LastIndexUsed());

      AssertEquals('$in single value implies filter', Int32(1),
        Int32(Col.Count('{"status":{"$in":["active"]},"dept":"eng","code":"A"}')));
      AssertEquals('$in single value uses partial index', 'active_dept_code',
        Col.LastIndexUsed());

      AssertEquals('$in mixed values query scans', Int32(4),
        Int32(Col.Count('{"status":{"$in":["active","inactive"]},"dept":"eng","code":"A"}')));
      AssertEquals('$in mixed values no index', '', Col.LastIndexUsed());

      AssertEquals('partial composite range count', Int32(1),
        Int32(Col.Count('{"status":"active","dept":"eng","code":{"$gte":"A"}}')));
      AssertEquals('partial composite range uses index',
        'active_dept_code', Col.LastIndexUsed());

      AssertEquals('partial composite $or count', Int32(2),
        Int32(Col.Count('{"$or":[{"status":"active","dept":"eng","code":"A"},' +
          '{"status":"active","dept":"ops","code":"A"}]}')));
      AssertEquals('partial composite $or uses index', 'active_dept_code',
        Col.LastIndexUsed());

      AssertEquals('$or with unplannable branch scans', Int32(2),
        Int32(Col.Count('{"$or":[{"status":"active","dept":"eng",' +
          '"code":"A"},{"dept":"ops"}]}')));
      AssertEquals('$or with unplannable branch no index', '',
        Col.LastIndexUsed());

      AssertTrue('rebuild partial index',
        Col.RebuildIndex('active_dept_code'));
      Defs := Col.IndexDefinitions();
      AssertEquals('rebuilt partial filter preserved', '{"status":"active"}',
        Defs[0].Filter);
      AssertEquals('rebuilt partial unique', Int32(1),
        Int32(Ord(Defs[0].Unique)));

      AssertEquals('rebuild all returns one', Int32(1),
        Int32(Col.RebuildIndexes()));
      Defs := Col.IndexDefinitions();
      AssertEquals('rebuild all preserves filter', '{"status":"active"}',
        Defs[0].Filter);

      Tx.Commit();
    finally
      Tx.Rollback();
    end;
  finally
    Db.Close();
  end;

  // Reopen: filter and partial uniqueness persist.
  Db := TSuzuneDatabase.Create(FPath);
  try
    Tx := Db.BeginRead();
    try
      Cat := TSuzuneCatalog.Create(Tx);
      AssertTrue('partial collection reopens',
        Cat.FindCollection('partials', Def));
      Col := TSuzuneCollection.Create(Tx, Cat, Def);
      Defs := Col.IndexDefinitions();
      AssertEquals('persisted index count', Int32(1), Int32(Length(Defs)));
      AssertEquals('persisted filter', '{"status":"active"}',
        Defs[0].Filter);
      AssertEquals('persisted implied query', Int32(1),
        Int32(Col.Count('{"status":"active","dept":"eng","code":"A"}')));
      AssertEquals('persisted index used', 'active_dept_code',
        Col.LastIndexUsed());
    finally
      Tx.Rollback();
    end;
  finally
    Db.Close();
  end;

  // Dropping the partial index removes the partial uniqueness constraint.
  Db := TSuzuneDatabase.Create(FPath);
  try
    Tx := Db.BeginWrite();
    try
      Cat := TSuzuneCatalog.Create(Tx);
      AssertTrue('partial collection found for drop',
        Cat.FindCollection('partials', Def));
      Col := TSuzuneCollection.Create(Tx, Cat, Def);
      AssertTrue('drop partial index',
        Col.DropIndex('active_dept_code'));
      AssertEquals('dropped partial index not used', Int32(1),
        Int32(Col.Count('{"status":"active","dept":"eng","code":"A"}')));
      AssertEquals('dropped partial index scans', '', Col.LastIndexUsed());
      Col.InsertOne('{"_id":"h","status":"active","dept":"eng","code":"A","v":8}');
      AssertEquals('duplicate allowed after drop', Int32(2),
        Int32(Col.Count('{"status":"active","dept":"eng","code":"A"}')));
      Col.CreateCompositePartialIndex('eng_idx', ['dept', 'status'],
        '{"dept":"eng"}');
      Defs := Col.IndexDefinitions();
      AssertEquals('composite partial built as statement',
        '{"dept":"eng"}', Defs[0].Filter);
      AssertEquals('implicit composite partial query', Int32(2),
        Int32(Col.Count('{"dept":"eng","status":"active"}')));
      AssertEquals('implicit composite partial index used', 'eng_idx',
        Col.LastIndexUsed());
      Tx.Commit();
    finally
      Tx.Rollback();
    end;
  finally
    Db.Close();
  end;
end;

procedure TSuzuneOnlineTest.TestInvalidPartialFilterOnEmptyCollection();
var
  Db: TSuzuneDatabase;
  Tx: TSuzuneTransaction;
  Cat: TSuzuneCatalog;
  Col: TSuzuneCollection;
  Def: TTableDef;
  Defs: TIndexDefArray;
  BadFilters: array of string;
  Caught: Boolean;
  I: Int;
begin
  Db := TSuzuneDatabase.Create(FPath);
  try
    Tx := Db.BeginWrite();
    try
      Cat := TSuzuneCatalog.Create(Tx);
      Def := Cat.CreateCollection('emptycoll');
      Col := TSuzuneCollection.Create(Tx, Cat, Def);

      SetLength(BadFilters, 6);
      BadFilters[0] := '{"$and":"not_an_array"}';
      BadFilters[1] := '{"x":{"$in":"not_array"}}';
      BadFilters[2] := '{"x":{"$exists":1}}';
      BadFilters[3] := '{"x":{"$foo":1}}';
      BadFilters[4] := '{"x":{"$type":"bogus"}}';
      BadFilters[5] := '{"x":{"$regex":"["}}';
      for I := 0 to High(BadFilters) do
      begin
        Caught := False;
        try
          Col.CreatePartialIndex('bad' + IntToStr(I), 'x', BadFilters[I]);
        except
          on E: ESuzuneError do Caught := True;
        end;
        AssertTrue('invalid partial filter rejected: ' + BadFilters[I],
          Caught);
      end;
      AssertEquals('invalid partial filters not registered', Int32(0),
        Int32(Length(Col.IndexDefinitions())));

      Col.CreatePartialIndex('valid_range', 'x', '{"x":{"$gte":0}}');
      Defs := Col.IndexDefinitions();
      AssertEquals('valid partial filter registered', Int32(1),
        Int32(Length(Defs)));
      AssertEquals('valid partial filter stored', '{"x":{"$gte":0}}',
        Defs[0].Filter);

      // The collection remains writable after rejected filters, including
      // documents outside the valid partial filter.
      Col.InsertOne('{"x":1}');
      Col.InsertOne('{"x":-1}');
      AssertEquals('collection writable after rejected filters', Int32(2),
        Int32(Col.Count('{}')));
      AssertEquals('partial filter maintenance works', Int32(1),
        Int32(Col.Count('{"x":1}')));
      AssertEquals('non-matching document still stored', Int32(1),
        Int32(Col.Count('{"x":-1}')));
      AssertEquals('range partial filter not planned', '',
        Col.LastIndexUsed());

      Tx.Commit();
    finally
      Tx.Rollback();
    end;
  finally
    Db.Close();
  end;
end;

{ ---- online rebuilds ----------------------------------------------------- }

procedure TSuzuneOnlineTest.TestOnlineRebuildPrimitives();
var
  Db: TSuzuneDatabase;
  Tx: TSuzuneTransaction;
  Cat: TSuzuneCatalog;
  Col: TSuzuneCollection;
  Def: TTableDef;
  Docs: array of string;
  Keys: array of string;
  Root: TPageNo;
  DefBefore, DefNow: TIndexDef;
  IndexDef: TIndexDef;
  Done: Boolean;
  Count, I: Int;
  Cursor: TSuzuneDocumentCursor;
  Caught: Boolean;
begin
  Db := TSuzuneDatabase.Create(FPath);
  try
    Tx := Db.BeginWrite();
    try
      Cat := TSuzuneCatalog.Create(Tx);
      Def := Cat.CreateCollection('online');
      Col := TSuzuneCollection.Create(Tx, Cat, Def);
      SetLength(Docs, 10);
      SetLength(Keys, 10);
      for I := 1 to 10 do
      begin
        Docs[I - 1] := '{"_id":"d' + Pad2(I) + '","n":' + IntToStr(I) + '}';
        Keys[I - 1] := 'sd' + Pad2(I);
        Col.InsertOne(Docs[I - 1]);
      end;
      Root := BuildLegacyIndexRoot(Tx, Docs, Keys, ['n'], False);
      IndexDef := Cat.RegisterIndexDef('online', 'n_idx', ['n'], True,
        False, Root, IndexEncodingLegacy);
      AssertTrue('legacy test index is unique', IndexDef.Unique);
      Tx.Commit();
    finally
      Tx.Rollback();
    end;

    AssertTrue('legacy index loaded', GetIndexDef(Db, 'online', 'n_idx',
      DefBefore));
    AssertEquals('initial legacy encoding', Int32(IndexEncodingLegacy),
      Int32(DefBefore.EncodingVersion));

    AssertTrue('begin online rebuild',
      BeginOnlineIndexRebuild(Db, 'online', 'n_idx'));
    AssertTrue('active rebuild state visible', GetIndexDef(Db, 'online',
      'n_idx', DefNow));
    AssertTrue('rebuild session set', DefNow.RebuildSessionId <> 0);
    AssertTrue('rebuild token set', DefNow.RebuildToken <> 0);
    AssertTrue('shadow root allocated', DefNow.RebuildRootPage <> 0);
    AssertEquals('old encoding remains while rebuilding',
      Int32(IndexEncodingLegacy), Int32(DefNow.EncodingVersion));

    Done := False;
    Count := AdvanceOnlineIndexRebuild(Db, 'online', 'n_idx', 2, Done);
    AssertTrue('first batch not done', not Done);
    AssertEquals('first batch scanned two', Int32(2), Int32(Count));

    // Interleave writes after d01/d02 were scanned:
    //   d00 inserted before the scan cursor,
    //   d01 (scanned) and d09 (not yet scanned) updated,
    //   d02 (scanned) and d08 (not yet scanned) deleted,
    //   d11 inserted after the scan cursor.
    Tx := Db.BeginWrite();
    try
      Cat := TSuzuneCatalog.Create(Tx);
      AssertTrue('write online collection found',
        Cat.FindCollection('online', Def));
      Col := TSuzuneCollection.Create(Tx, Cat, Def);
      Col.InsertOne('{"_id":"d00","n":0}');
      AssertTrue('update scanned d01', Col.UpdateOne('{"_id":"d01"}',
        '{"$set":{"n":100}}'));
      AssertTrue('update unscanned d09', Col.UpdateOne('{"_id":"d09"}',
        '{"$set":{"n":99}}'));
      AssertTrue('delete scanned d02', Col.DeleteOne('{"_id":"d02"}'));
      AssertTrue('delete unscanned d08', Col.DeleteOne('{"_id":"d08"}'));
      Col.InsertOne('{"_id":"d11","n":11}');
      Caught := False;
      try
        Col.InsertOne('{"_id":"dup5","n":5}');
      except
        on E: ESuzuneDuplicateKeyError do Caught := True;
      end;
      AssertTrue('unique rebuild rejects duplicate during build', Caught);
      Tx.Commit();
    finally
      Tx.Rollback();
    end;

    // Old index still answers while the shadow rebuild is in progress.
    Tx := Db.BeginRead();
    try
      Cat := TSuzuneCatalog.Create(Tx);
      AssertTrue('online collection found',
        Cat.FindCollection('online', Def));
      Col := TSuzuneCollection.Create(Tx, Cat, Def);
      AssertEquals('old index sees inserted d00', Int32(1),
        Int32(Col.Count('{"n":0}')));
      AssertEquals('old index used during rebuild', 'n_idx',
        Col.LastIndexUsed());
      AssertEquals('old index sees updated d01', Int32(1),
        Int32(Col.Count('{"n":100}')));
      AssertEquals('old index no longer sees deleted d02', Int32(0),
        Int32(Col.Count('{"n":2}')));
    finally
      Tx.Rollback();
    end;

    Done := False;
    Count := AdvanceOnlineIndexRebuild(Db, 'online', 'n_idx', 2, Done);
    AssertTrue('second batch not done', not Done);
    AssertEquals('second batch scanned two', Int32(2), Int32(Count));

    Tx := Db.BeginWrite();
    try
      Cat := TSuzuneCatalog.Create(Tx);
      AssertTrue('write online collection found again',
        Cat.FindCollection('online', Def));
      Col := TSuzuneCollection.Create(Tx, Cat, Def);
      AssertTrue('update scanned d03', Col.UpdateOne('{"_id":"d03"}',
        '{"$set":{"n":300}}'));
      Col.InsertOne('{"_id":"d12","n":12}');
      AssertTrue('delete scanned d04', Col.DeleteOne('{"_id":"d04"}'));
      Tx.Commit();
    finally
      Tx.Rollback();
    end;

    repeat
      Done := False;
      Count := AdvanceOnlineIndexRebuild(Db, 'online', 'n_idx', 2, Done);
    until Done;

    AssertTrue('rebuilt definition loaded', GetIndexDef(Db, 'online',
      'n_idx', DefNow));
    AssertEquals('rebuilt exact encoding', Int32(IndexEncodingCurrent),
      Int32(DefNow.EncodingVersion));
    AssertEquals('rebuilt state cleared', Int64(0),
      DefNow.RebuildSessionId);
    AssertEquals('rebuilt token cleared', Int64(0),
      DefNow.RebuildToken);
    AssertEquals('rebuilt shadow root cleared', Int64(0),
      Int64(DefNow.RebuildRootPage));
    AssertEquals('rebuilt scan key cleared', '', DefNow.RebuildLastKey);
    AssertTrue('rebuild changed root',
      DefNow.RootPage <> DefBefore.RootPage);

    Tx := Db.BeginRead();
    try
      Cat := TSuzuneCatalog.Create(Tx);
      AssertTrue('rebuilt collection found',
        Cat.FindCollection('online', Def));
      Col := TSuzuneCollection.Create(Tx, Cat, Def);
      AssertEquals('total documents after rebuild', Int32(10),
        Int32(Col.Count('{}')));
      AssertEquals('d00 indexed exactly', Int32(1),
        Int32(Col.Count('{"n":0}')));
      AssertEquals('d01 indexed exactly', Int32(1),
        Int32(Col.Count('{"n":100}')));
      AssertEquals('d03 indexed exactly', Int32(1),
        Int32(Col.Count('{"n":300}')));
      AssertEquals('deleted d02 absent', Int32(0),
        Int32(Col.Count('{"n":2}')));
      AssertEquals('updated d09 indexed', Int32(1),
        Int32(Col.Count('{"n":99}')));
      AssertEquals('inserted d12 indexed', Int32(1),
        Int32(Col.Count('{"n":12}')));
      AssertEquals('range count high', Int32(3),
        Int32(Col.Count('{"n":{"$gte":90}}')));
      AssertEquals('range count low', Int32(2),
        Int32(Col.Count('{"n":{"$lte":5}}')));
      AssertEquals('rebuilt index used for range', 'n_idx',
        Col.LastIndexUsed());
      Cursor := Col.Find('{"n":{"$gte":90}}');
      AssertEquals('range ids', 'd01,d03,d09', IdList(Cursor));
    finally
      Tx.Rollback();
    end;
  finally
    Db.Close();
  end;

  // Reopen: the upgraded definition and data survive.
  Db := TSuzuneDatabase.Create(FPath);
  try
    AssertTrue('reopened rebuilt definition', GetIndexDef(Db, 'online',
      'n_idx', DefNow));
    AssertEquals('reopened exact encoding', Int32(IndexEncodingCurrent),
      Int32(DefNow.EncodingVersion));
    AssertEquals('reopened rebuild cleared', Int64(0),
      DefNow.RebuildSessionId);
    Tx := Db.BeginRead();
    try
      Cat := TSuzuneCatalog.Create(Tx);
      AssertTrue('reopened online collection found',
        Cat.FindCollection('online', Def));
      Col := TSuzuneCollection.Create(Tx, Cat, Def);
      AssertEquals('reopened range count', Int32(3),
        Int32(Col.Count('{"n":{"$gte":90}}')));
    finally
      Tx.Rollback();
    end;
  finally
    Db.Close();
  end;
end;

procedure TSuzuneOnlineTest.TestOnlineRebuildIntegerIds();
var
  Db: TSuzuneDatabase;
  Tx: TSuzuneTransaction;
  Cat: TSuzuneCatalog;
  Col: TSuzuneCollection;
  Def: TTableDef;
  DefNow: TIndexDef;
  Done: Boolean;
  I: Int;
begin
  Db := TSuzuneDatabase.Create(FPath);
  try
    Tx := Db.BeginWrite();
    try
      Cat := TSuzuneCatalog.Create(Tx);
      Def := Cat.CreateCollection('intids');
      Col := TSuzuneCollection.Create(Tx, Cat, Def);
      for I := 1 to 15 do
        Col.InsertOne('{"n":' + IntToStr(I) + '}');
      Col.CreateIndex('n_idx', 'n');
      Tx.Commit();
    finally
      Tx.Rollback();
    end;

    AssertTrue('begin integer-id rebuild',
      BeginOnlineIndexRebuild(Db, 'intids', 'n_idx'));
    repeat
      Done := False;
      AdvanceOnlineIndexRebuild(Db, 'intids', 'n_idx', 3, Done);
    until Done;

    AssertTrue('integer-id def loaded', GetIndexDef(Db, 'intids', 'n_idx',
      DefNow));
    AssertEquals('integer-id rebuild cleared', Int64(0),
      DefNow.RebuildSessionId);
    AssertEquals('integer-id exact encoding', Int32(IndexEncodingCurrent),
      Int32(DefNow.EncodingVersion));

    Tx := Db.BeginRead();
    try
      Cat := TSuzuneCatalog.Create(Tx);
      AssertTrue('integer-id collection found',
        Cat.FindCollection('intids', Def));
      Col := TSuzuneCollection.Create(Tx, Cat, Def);
      AssertEquals('integer-id total', Int32(15), Int32(Col.Count('{}')));
      AssertEquals('integer-id range count', Int32(6),
        Int32(Col.Count('{"n":{"$gte":10}}')));
      AssertEquals('integer-id index used', 'n_idx', Col.LastIndexUsed());
    finally
      Tx.Rollback();
    end;
  finally
    Db.Close();
  end;
end;

procedure TSuzuneOnlineTest.TestOnlineRebuildEmptyCollection();
var
  Db: TSuzuneDatabase;
  Tx: TSuzuneTransaction;
  Cat: TSuzuneCatalog;
  Col: TSuzuneCollection;
  Def: TTableDef;
  DefBefore, DefNow: TIndexDef;
  Done: Boolean;
begin
  Db := TSuzuneDatabase.Create(FPath);
  try
    Tx := Db.BeginWrite();
    try
      Cat := TSuzuneCatalog.Create(Tx);
      Def := Cat.CreateCollection('emptyidx');
      Col := TSuzuneCollection.Create(Tx, Cat, Def);
      Col.CreateIndex('n_idx', 'n');
      Tx.Commit();
    finally
      Tx.Rollback();
    end;

    AssertTrue('empty rebuild def', GetIndexDef(Db, 'emptyidx', 'n_idx',
      DefBefore));
    AssertTrue('begin empty rebuild', BeginOnlineIndexRebuild(Db,
      'emptyidx', 'n_idx'));
    Done := False;
    AssertEquals('empty rebuild advances zero docs', Int32(0),
      Int32(AdvanceOnlineIndexRebuild(Db, 'emptyidx', 'n_idx', 10, Done)));
    AssertTrue('empty rebuild reports done', Done);
    AssertTrue('empty rebuild def after', GetIndexDef(Db, 'emptyidx',
      'n_idx', DefNow));
    AssertEquals('empty rebuild session cleared', Int64(0),
      DefNow.RebuildSessionId);
    AssertEquals('empty rebuild token cleared', Int64(0),
      DefNow.RebuildToken);
    AssertEquals('empty rebuild exact encoding', Int32(IndexEncodingCurrent),
      Int32(DefNow.EncodingVersion));
    AssertTrue('empty rebuild swapped root',
      DefNow.RootPage <> DefBefore.RootPage);

    Tx := Db.BeginRead();
    try
      Cat := TSuzuneCatalog.Create(Tx);
      AssertTrue('empty rebuild collection found',
        Cat.FindCollection('emptyidx', Def));
      Col := TSuzuneCollection.Create(Tx, Cat, Def);
      AssertEquals('empty rebuild count', Int32(0), Int32(Col.Count('{}')));
    finally
      Tx.Rollback();
    end;
  finally
    Db.Close();
  end;
end;

procedure TSuzuneOnlineTest.TestOnlineRebuildOwnershipToken();
var
  Db: TSuzuneDatabase;
  Tx: TSuzuneTransaction;
  Cat: TSuzuneCatalog;
  Col: TSuzuneCollection;
  Def: TTableDef;
  DefNow: TIndexDef;
  Token1, Token2: Int64;
  Done, Caught: Boolean;
begin
  Db := TSuzuneDatabase.Create(FPath);
  try
    Tx := Db.BeginWrite();
    try
      Cat := TSuzuneCatalog.Create(Tx);
      Def := Cat.CreateCollection('tok');
      Col := TSuzuneCollection.Create(Tx, Cat, Def);
      Col.InsertOne('{"_id":"d1","n":1}');
      Col.InsertOne('{"_id":"d2","n":2}');
      Col.InsertOne('{"_id":"d3","n":3}');
      Col.InsertOne('{"_id":"d4","n":4}');
      Col.CreateIndex('n_idx', 'n');
      Tx.Commit();
    finally
      Tx.Rollback();
    end;

    AssertTrue('begin token rebuild', BeginOnlineIndexRebuildToken(Db, 'tok',
      'n_idx', Token1));
    AssertTrue('token is non-zero', Token1 <> 0);
    AssertTrue('token def loaded', GetIndexDef(Db, 'tok', 'n_idx', DefNow));
    AssertEquals('stored token matches', Int64(Token1),
      DefNow.RebuildToken);

    if Token1 = 1 then
      Token2 := 2
    else
      Token2 := 1;

    // A wrong token cannot advance the rebuild and its failure cleanup must
    // not abort the real attempt.
    Caught := False;
    try
      Done := False;
      AdvanceOnlineIndexRebuild(Db, 'tok', 'n_idx', 1, Done, Token2);
    except
      on E: ESuzuneStateError do Caught := True;
    end;
    AssertTrue('wrong token advance rejected', Caught);
    AssertTrue('wrong token advance def loaded', GetIndexDef(Db, 'tok',
      'n_idx', DefNow));
    AssertEquals('wrong token advance kept state', Int64(Token1),
      DefNow.RebuildToken);

    AbortOnlineIndexRebuild(Db, 'tok', 'n_idx', Token2);
    AssertTrue('wrong token abort def loaded', GetIndexDef(Db, 'tok',
      'n_idx', DefNow));
    AssertEquals('wrong token abort kept state', Int64(Token1),
      DefNow.RebuildToken);

    Done := False;
    AssertEquals('correct token advance works', Int32(1),
      Int32(AdvanceOnlineIndexRebuild(Db, 'tok', 'n_idx', 1, Done,
        Token1)));
    AssertFalse('correct token advance not done', Done);

    AbortOnlineIndexRebuild(Db, 'tok', 'n_idx', Token1);
    AssertTrue('correct token abort def loaded', GetIndexDef(Db, 'tok',
      'n_idx', DefNow));
    AssertEquals('correct token abort cleared session', Int64(0),
      DefNow.RebuildSessionId);
    AssertEquals('correct token abort cleared token', Int64(0),
      DefNow.RebuildToken);

    // A fresh attempt gets a fresh token and can complete normally.
    AssertTrue('second token begin', BeginOnlineIndexRebuildToken(Db, 'tok',
      'n_idx', Token1));
    repeat
      Done := False;
      AdvanceOnlineIndexRebuild(Db, 'tok', 'n_idx', 2, Done, Token1);
    until Done;
    AssertTrue('completed token def', GetIndexDef(Db, 'tok', 'n_idx',
      DefNow));
    AssertEquals('completed token cleared', Int64(0),
      DefNow.RebuildToken);
    AssertEquals('completed session cleared', Int64(0),
      DefNow.RebuildSessionId);
    AssertEquals('completed encoding exact', Int32(IndexEncodingCurrent),
      Int32(DefNow.EncodingVersion));
  finally
    Db.Close();
  end;
end;

procedure TSuzuneOnlineTest.TestOverlappingRebuildJobs();
var
  Db: TSuzuneDatabase;
  Tx: TSuzuneTransaction;
  Cat: TSuzuneCatalog;
  Col: TSuzuneCollection;
  Def: TTableDef;
  DefA, DefB, DefNow: TIndexDef;
  Job: TSuzuneIndexRebuildJob;
  Token: Int64;
  OldARoot, OldBRoot: TPageNo;
begin
  Db := TSuzuneDatabase.Create(FPath);
  try
    Tx := Db.BeginWrite();
    try
      Cat := TSuzuneCatalog.Create(Tx);
      Def := Cat.CreateCollection('ov');
      Col := TSuzuneCollection.Create(Tx, Cat, Def);
      Col.InsertOne('{"_id":"d1","n":1,"m":10}');
      Col.InsertOne('{"_id":"d2","n":2,"m":20}');
      Col.InsertOne('{"_id":"d3","n":3,"m":30}');
      Col.InsertOne('{"_id":"d4","n":4,"m":40}');
      Col.CreateIndex('a_idx', 'n');
      Col.CreateIndex('b_idx', 'm');
      Tx.Commit();
    finally
      Tx.Rollback();
    end;

    AssertTrue('overlap a def', GetIndexDef(Db, 'ov', 'a_idx', DefA));
    AssertTrue('overlap b def', GetIndexDef(Db, 'ov', 'b_idx', DefB));
    OldARoot := DefA.RootPage;
    OldBRoot := DefB.RootPage;

    // Manually own a rebuild of b_idx before the "all indexes" job starts.
    AssertTrue('manual b begin', BeginOnlineIndexRebuildToken(Db, 'ov',
      'b_idx', Token));
    AssertTrue('manual b token', Token <> 0);

    Job := StartIndexRebuilds(Db, 'ov', 1);
    Job.Wait();

    // a_idx is rebuilt, then b_idx's Begin fails. That failure must not
    // abort the pre-existing b_idx rebuild.
    AssertFalse('overlap job did not complete', Job.Completed);
    AssertTrue('overlap job reported error', Job.ErrorMessage <> '');
    AssertTrue('overlap a after', GetIndexDef(Db, 'ov', 'a_idx', DefNow));
    AssertEquals('overlap a completed session', Int64(0),
      DefNow.RebuildSessionId);
    AssertTrue('overlap a root replaced', DefNow.RootPage <> OldARoot);
    AssertTrue('overlap b after', GetIndexDef(Db, 'ov', 'b_idx', DefNow));
    AssertEquals('overlap b session kept', Int64(Db.SessionId),
      DefNow.RebuildSessionId);
    AssertEquals('overlap b token kept', Int64(Token),
      DefNow.RebuildToken);
    AssertEquals('overlap b root kept', Int64(OldBRoot),
      Int64(DefNow.RootPage));

    AbortOnlineIndexRebuild(Db, 'ov', 'b_idx', Token);
    AssertTrue('overlap b aborted def', GetIndexDef(Db, 'ov', 'b_idx',
      DefNow));
    AssertEquals('overlap b abort cleared', Int64(0),
      DefNow.RebuildSessionId);
  finally
    Db.Close();
  end;
end;

procedure TSuzuneOnlineTest.TestOnlineRebuildAbortAndRecovery();
var
  Db: TSuzuneDatabase;
  Tx: TSuzuneTransaction;
  Cat: TSuzuneCatalog;
  Col: TSuzuneCollection;
  Def: TTableDef;
  DefBefore, DefNow, BadDef: TIndexDef;
  Shadow: TSuzuneBTree;
  Keys: TStringList;
  Parsed: TJSONData;
  Posting: TStringList;
  Done: Boolean;
  OldRoot: TPageNo;
  J: Int;
  Caught: Boolean;
begin
  Db := TSuzuneDatabase.Create(FPath);
  try
    Tx := Db.BeginWrite();
    try
      Cat := TSuzuneCatalog.Create(Tx);
      Def := Cat.CreateCollection('recover');
      Col := TSuzuneCollection.Create(Tx, Cat, Def);
      Col.InsertOne('{"_id":"d01","n":1}');
      Col.InsertOne('{"_id":"d02","n":2}');
      Col.InsertOne('{"_id":"d03","n":3}');
      Col.InsertOne('{"_id":"d04","n":4}');
      Col.InsertOne('{"_id":"d05","n":5}');
      Col.CreateIndex('n_idx', 'n');
      Tx.Commit();
    finally
      Tx.Rollback();
    end;

    AssertTrue('initial def loaded', GetIndexDef(Db, 'recover', 'n_idx',
      DefBefore));
    OldRoot := DefBefore.RootPage;

    // Abort after one batch: old index and definition remain untouched.
    AssertTrue('begin for abort', BeginOnlineIndexRebuild(Db, 'recover',
      'n_idx'));
    Done := False;
    AdvanceOnlineIndexRebuild(Db, 'recover', 'n_idx', 2, Done);
    AbortOnlineIndexRebuild(Db, 'recover', 'n_idx');
    AssertTrue('aborted def loaded', GetIndexDef(Db, 'recover', 'n_idx',
      DefNow));
    AssertEquals('abort cleared session', Int64(0),
      DefNow.RebuildSessionId);
    AssertEquals('abort cleared shadow', Int64(0),
      Int64(DefNow.RebuildRootPage));
    AssertEquals('abort kept root', Int64(OldRoot),
      Int64(DefNow.RootPage));
    AssertEquals('abort kept encoding', Int32(IndexEncodingCurrent),
      Int32(DefNow.EncodingVersion));

    Caught := False;
    try
      Done := False;
      AdvanceOnlineIndexRebuild(Db, 'recover', 'n_idx', 2, Done);
    except
      on E: ESuzuneStateError do Caught := True;
    end;
    AssertTrue('advance after abort is rejected', Caught);

    Tx := Db.BeginRead();
    try
      Cat := TSuzuneCatalog.Create(Tx);
      AssertTrue('abort collection found',
        Cat.FindCollection('recover', Def));
      Col := TSuzuneCollection.Create(Tx, Cat, Def);
      AssertEquals('old index works after abort', Int32(1),
        Int32(Col.Count('{"n":3}')));
      AssertEquals('old index used after abort', 'n_idx',
        Col.LastIndexUsed());
    finally
      Tx.Rollback();
    end;

    // A synchronous rebuild supersedes and clears an active online rebuild.
    AssertTrue('begin for sync supersede', BeginOnlineIndexRebuild(Db,
      'recover', 'n_idx'));
    Done := False;
    AdvanceOnlineIndexRebuild(Db, 'recover', 'n_idx', 2, Done);
    Tx := Db.BeginWrite();
    try
      Cat := TSuzuneCatalog.Create(Tx);
      AssertTrue('sync collection found',
        Cat.FindCollection('recover', Def));
      Col := TSuzuneCollection.Create(Tx, Cat, Def);
      AssertTrue('sync rebuild succeeds', Col.RebuildIndex('n_idx'));
      Tx.Commit();
    finally
      Tx.Rollback();
    end;
    AssertTrue('superseded def loaded', GetIndexDef(Db, 'recover', 'n_idx',
      DefNow));
    AssertEquals('sync rebuild cleared session', Int64(0),
      DefNow.RebuildSessionId);
    AssertTrue('sync rebuild changed root',
      DefNow.RootPage <> OldRoot);

    // Simulate a process crash that left a shadow rebuild active.
    AssertTrue('pre-crash def loaded', GetIndexDef(Db, 'recover', 'n_idx',
      DefBefore));
    Tx := Db.BeginWrite();
    try
      Cat := TSuzuneCatalog.Create(Tx);
      Shadow := TSuzuneBTree.Create(Tx, 0);
      Parsed := GetJSON('{"n":1}');
      Keys := EncodeCompositeIndexKeys(TJSONObject(Parsed), ['n'], False,
        IndexEncodingCurrent);
      Posting := TStringList.Create();
      Posting.Add('sd01');
      for J := 0 to Keys.Count - 1 do
        Shadow.Put(Keys[J], EncodePostingList(Posting));
      BadDef := DefBefore;
      BadDef.RebuildRootPage := Shadow.RootPage();
      BadDef.RebuildLastKey := 'sd01';
      BadDef.RebuildSessionId := 987654321;
      if BadDef.RebuildSessionId = Db.SessionId then
        BadDef.RebuildSessionId := 987654322;
      BadDef.RebuildToken := 987654323;
      Cat.UpdateIndexDef(BadDef);
      Tx.Commit();
    finally
      Tx.Rollback();
    end;
  finally
    Db.Close();
  end;

  // A new session must clean the orphaned shadow state on writable open.
  Db := TSuzuneDatabase.Create(FPath);
  try
    Tx := Db.BeginWrite();
    try
      Cat := TSuzuneCatalog.Create(Tx);
      AssertTrue('recovery collection found',
        Cat.FindCollection('recover', Def));
      Col := TSuzuneCollection.Create(Tx, Cat, Def);
      Tx.Commit();
    finally
      Tx.Rollback();
    end;
    AssertTrue('recovered def loaded', GetIndexDef(Db, 'recover', 'n_idx',
      DefNow));
    AssertEquals('stale session cleared', Int64(0),
      DefNow.RebuildSessionId);
    AssertEquals('stale shadow root cleared', Int64(0),
      Int64(DefNow.RebuildRootPage));
    AssertEquals('stale rebuild token cleared', Int64(0),
      DefNow.RebuildToken);
    AssertEquals('stale scan key cleared', '', DefNow.RebuildLastKey);
    AssertEquals('stale cleanup kept root', Int64(DefBefore.RootPage),
      Int64(DefNow.RootPage));
    AssertEquals('stale cleanup kept encoding',
      Int32(DefBefore.EncodingVersion), Int32(DefNow.EncodingVersion));
    Tx := Db.BeginRead();
    try
      Cat := TSuzuneCatalog.Create(Tx);
      AssertTrue('recovered read collection found',
        Cat.FindCollection('recover', Def));
      Col := TSuzuneCollection.Create(Tx, Cat, Def);
      AssertEquals('recovered index still answers', Int32(1),
        Int32(Col.Count('{"n":3}')));
      AssertEquals('recovered index used', 'n_idx', Col.LastIndexUsed());
    finally
      Tx.Rollback();
    end;
  finally
    Db.Close();
  end;
end;

procedure TSuzuneOnlineTest.TestOnlineRebuildFailureCleanup();
var
  Db: TSuzuneDatabase;
  Tx: TSuzuneTransaction;
  Cat: TSuzuneCatalog;
  Col: TSuzuneCollection;
  Def: TTableDef;
  Docs, Keys: array of string;
  Root: TPageNo;
  DefBefore, DefNow, IndexDef: TIndexDef;
  Done: Boolean;
  Caught: Boolean;
begin
  Db := TSuzuneDatabase.Create(FPath);
  try
    Tx := Db.BeginWrite();
    try
      Cat := TSuzuneCatalog.Create(Tx);
      Def := Cat.CreateCollection('badonline');
      Col := TSuzuneCollection.Create(Tx, Cat, Def);
      SetLength(Docs, 2);
      SetLength(Keys, 2);
      Docs[0] := '{"_id":"d1","n":1}';
      Docs[1] := '{"_id":"d2","n":1}';
      Keys[0] := 'sd1';
      Keys[1] := 'sd2';
      Col.InsertOne(Docs[0]);
      Col.InsertOne(Docs[1]);
      Root := BuildLegacyIndexRoot(Tx, Docs, Keys, ['n'], False);
      IndexDef := Cat.RegisterIndexDef('badonline', 'n_idx', ['n'], True,
        False, Root, IndexEncodingLegacy);
      Tx.Commit();
    finally
      Tx.Rollback();
    end;

    AssertTrue('bad online def loaded', GetIndexDef(Db, 'badonline',
      'n_idx', DefBefore));
    AssertTrue('begin failing online rebuild', BeginOnlineIndexRebuild(Db,
      'badonline', 'n_idx'));

    Done := False;
    AssertEquals('first failing batch scanned one', Int32(1),
      Int32(AdvanceOnlineIndexRebuild(Db, 'badonline', 'n_idx', 1, Done)));
    AssertFalse('first failing batch not done', Done);

    Caught := False;
    try
      Done := False;
      AdvanceOnlineIndexRebuild(Db, 'badonline', 'n_idx', 1, Done);
    except
      on E: ESuzuneDuplicateKeyError do Caught := True;
    end;
    AssertTrue('online rebuild duplicate detected', Caught);

    AssertTrue('failed rebuild def loaded', GetIndexDef(Db, 'badonline',
      'n_idx', DefNow));
    AssertEquals('failed rebuild session cleared', Int64(0),
      DefNow.RebuildSessionId);
    AssertEquals('failed rebuild shadow cleared', Int64(0),
      Int64(DefNow.RebuildRootPage));
    AssertEquals('failed rebuild scan key cleared', '',
      DefNow.RebuildLastKey);
    AssertEquals('failed rebuild kept root', Int64(DefBefore.RootPage),
      Int64(DefNow.RootPage));
    AssertEquals('failed rebuild kept encoding',
      Int32(DefBefore.EncodingVersion), Int32(DefNow.EncodingVersion));

    Tx := Db.BeginRead();
    try
      Cat := TSuzuneCatalog.Create(Tx);
      AssertTrue('failed rebuild collection found',
        Cat.FindCollection('badonline', Def));
      Col := TSuzuneCollection.Create(Tx, Cat, Def);
      AssertEquals('old index still answers', Int32(2),
        Int32(Col.Count('{"n":1}')));
      AssertEquals('old index still used', 'n_idx', Col.LastIndexUsed());
    finally
      Tx.Rollback();
    end;
  finally
    Db.Close();
  end;
end;

procedure TSuzuneOnlineTest.TestOnlineRebuildDropDuringRebuild();
var
  Db: TSuzuneDatabase;
  Tx: TSuzuneTransaction;
  Cat: TSuzuneCatalog;
  Col: TSuzuneCollection;
  Def: TTableDef;
  DefNow: TIndexDef;
  Done: Boolean;
begin
  Db := TSuzuneDatabase.Create(FPath);
  try
    Tx := Db.BeginWrite();
    try
      Cat := TSuzuneCatalog.Create(Tx);
      Def := Cat.CreateCollection('droponline');
      Col := TSuzuneCollection.Create(Tx, Cat, Def);
      Col.InsertOne('{"_id":"d1","n":1}');
      Col.InsertOne('{"_id":"d2","n":2}');
      Col.CreateIndex('tmp_idx', 'n');
      Tx.Commit();
    finally
      Tx.Rollback();
    end;

    AssertTrue('begin rebuild before drop', BeginOnlineIndexRebuild(Db,
      'droponline', 'tmp_idx'));
    Done := False;
    AdvanceOnlineIndexRebuild(Db, 'droponline', 'tmp_idx', 1, Done);

    Tx := Db.BeginWrite();
    try
      Cat := TSuzuneCatalog.Create(Tx);
      AssertTrue('drop collection found',
        Cat.FindCollection('droponline', Def));
      Col := TSuzuneCollection.Create(Tx, Cat, Def);
      AssertTrue('drop index during rebuild', Col.DropIndex('tmp_idx'));
      Col.InsertOne('{"_id":"d3","n":3}');
      AssertEquals('collection usable after drop', Int32(3),
        Int32(Col.Count('{}')));
      Tx.Commit();
    finally
      Tx.Rollback();
    end;

    AssertFalse('dropped rebuild index absent',
      GetIndexDef(Db, 'droponline', 'tmp_idx', DefNow));
    Tx := Db.BeginRead();
    try
      Cat := TSuzuneCatalog.Create(Tx);
      AssertTrue('post-drop collection found',
        Cat.FindCollection('droponline', Def));
      Col := TSuzuneCollection.Create(Tx, Cat, Def);
      AssertEquals('post-drop index count', Int32(0),
        Int32(Length(Col.IndexDefinitions())));
      AssertEquals('post-drop query', Int32(1),
        Int32(Col.Count('{"n":3}')));
      AssertEquals('post-drop scan', '', Col.LastIndexUsed());
    finally
      Tx.Rollback();
    end;
  finally
    Db.Close();
  end;
end;

{ ---- background jobs ----------------------------------------------------- }

procedure TSuzuneOnlineTest.TestBackgroundIndexRebuild();
var
  Db: TSuzuneDatabase;
  Tx: TSuzuneTransaction;
  Cat: TSuzuneCatalog;
  Col: TSuzuneCollection;
  Def: TTableDef;
  Job: TSuzuneIndexRebuildJob;
  Writer: TOnlineWriterThread;
  DefN, DefTag, DefUq: TIndexDef;
  BeforeN, BeforeTag, BeforeUq: TPageNo;
  I: Int;
  Caught: Boolean;
begin
  Db := TSuzuneDatabase.Create(FPath);
  try
    Tx := Db.BeginWrite();
    try
      Cat := TSuzuneCatalog.Create(Tx);
      Def := Cat.CreateCollection('bg');
      Col := TSuzuneCollection.Create(Tx, Cat, Def);
      for I := 1 to 40 do
        Col.InsertOne('{"_id":"d' + Pad2(I) + '","n":' + IntToStr(I) +
          ',"tag":"' + IntToStr(I mod 2) + '","seq":' + IntToStr(I) + '}');
      Col.CreateUniqueIndex('n_idx', 'n');
      Col.CreateIndex('tag_idx', 'tag');
      Col.CreatePartialUniqueIndex('tag0_seq_uq', 'seq', '{"tag":"0"}');
      Tx.Commit();
    finally
      Tx.Rollback();
    end;

    AssertTrue('bg n def loaded', GetIndexDef(Db, 'bg', 'n_idx', DefN));
    AssertTrue('bg tag def loaded', GetIndexDef(Db, 'bg', 'tag_idx', DefTag));
    AssertTrue('bg partial def loaded', GetIndexDef(Db, 'bg',
      'tag0_seq_uq', DefUq));
    BeforeN := DefN.RootPage;
    BeforeTag := DefTag.RootPage;
    BeforeUq := DefUq.RootPage;

    Writer := TOnlineWriterThread.Create(Db, 'bg', 20);
    Writer.Start();
    Job := StartIndexRebuilds(Db, 'bg', 1);
    Job.Wait();
    Writer.WaitFor();

    AssertFalse('writer thread failed: ' + Writer.ErrorMessage,
      Writer.Failed);
    AssertTrue('background rebuild completed', Job.Completed);
    AssertEquals('background rebuild error', '', Job.ErrorMessage);
    AssertTrue('background rebuild scanned documents',
      Job.ScannedDocuments >= 120);
    AssertEquals('background jobs unregistered', Int32(0),
      Int32(Db.ActiveBackgroundJobs));

    AssertTrue('bg n def after', GetIndexDef(Db, 'bg', 'n_idx', DefN));
    AssertTrue('bg tag def after', GetIndexDef(Db, 'bg', 'tag_idx', DefTag));
    AssertTrue('bg partial def after', GetIndexDef(Db, 'bg',
      'tag0_seq_uq', DefUq));
    AssertEquals('n rebuild cleared', Int64(0), DefN.RebuildSessionId);
    AssertEquals('tag rebuild cleared', Int64(0), DefTag.RebuildSessionId);
    AssertEquals('partial rebuild cleared', Int64(0),
      DefUq.RebuildSessionId);
    AssertEquals('n encoding exact', Int32(IndexEncodingCurrent),
      Int32(DefN.EncodingVersion));
    AssertEquals('tag encoding exact', Int32(IndexEncodingCurrent),
      Int32(DefTag.EncodingVersion));
    AssertEquals('partial encoding exact', Int32(IndexEncodingCurrent),
      Int32(DefUq.EncodingVersion));
    AssertEquals('partial filter preserved', '{"tag":"0"}',
      DefUq.Filter);
    AssertTrue('n root replaced', DefN.RootPage <> BeforeN);
    AssertTrue('tag root replaced', DefTag.RootPage <> BeforeTag);
    AssertTrue('partial root replaced', DefUq.RootPage <> BeforeUq);

    // The rebuilt unique and partial-unique indexes enforce their scopes.
    Tx := Db.BeginWrite();
    try
      Cat := TSuzuneCatalog.Create(Tx);
      AssertTrue('bg unique collection found',
        Cat.FindCollection('bg', Def));
      Col := TSuzuneCollection.Create(Tx, Cat, Def);
      Caught := False;
      try
        Col.InsertOne('{"_id":"dup21","n":21}');
      except
        on E: ESuzuneDuplicateKeyError do Caught := True;
      end;
      AssertTrue('rebuilt unique index rejects duplicate', Caught);
      Caught := False;
      try
        Col.InsertOne('{"_id":"dup_seq","n":9999,"tag":"0","seq":1}');
      except
        on E: ESuzuneDuplicateKeyError do Caught := True;
      end;
      AssertTrue('rebuilt partial unique rejects filtered duplicate',
        Caught);
      // The same seq outside the filter is allowed.
      Col.InsertOne('{"_id":"ok_seq","n":9998,"tag":"1","seq":1}');
    finally
      Tx.Rollback();
    end;

    Tx := Db.BeginRead();
    try
      Cat := TSuzuneCatalog.Create(Tx);
      AssertTrue('background collection found',
        Cat.FindCollection('bg', Def));
      Col := TSuzuneCollection.Create(Tx, Cat, Def);
      AssertEquals('background total docs', Int32(40),
        Int32(Col.Count('{}')));
      AssertEquals('background updated count', Int32(20),
        Int32(Col.Count('{"n":{"$gte":1000}}')));
      AssertEquals('background range low empty', Int32(0),
        Int32(Col.Count('{"n":{"$lte":20}}')));
      AssertEquals('background boundary doc', Int32(1),
        Int32(Col.Count('{"n":21}')));
      AssertEquals('background tag query', Int32(10),
        Int32(Col.Count('{"tag":"0","n":{"$gte":1000}}')));
    finally
      Tx.Rollback();
    end;
  finally
    Db.Close();
  end;

  Db := TSuzuneDatabase.Create(FPath);
  try
    AssertTrue('reopened bg n def', GetIndexDef(Db, 'bg', 'n_idx', DefN));
    AssertEquals('reopened bg n state', Int64(0), DefN.RebuildSessionId);
    Tx := Db.BeginRead();
    try
      Cat := TSuzuneCatalog.Create(Tx);
      AssertTrue('reopened bg collection found',
        Cat.FindCollection('bg', Def));
      Col := TSuzuneCollection.Create(Tx, Cat, Def);
      AssertEquals('reopened bg range', Int32(20),
        Int32(Col.Count('{"n":{"$gte":1000}}')));
    finally
      Tx.Rollback();
    end;
  finally
    Db.Close();
  end;
end;

procedure TSuzuneOnlineTest.TestBackgroundIndexRebuildCancel();
var
  Db: TSuzuneDatabase;
  Tx: TSuzuneTransaction;
  Cat: TSuzuneCatalog;
  Col: TSuzuneCollection;
  Def: TTableDef;
  Job: TSuzuneIndexRebuildJob;
  DefNow: TIndexDef;
  I: Int;
  Completed: Boolean;
begin
  Db := TSuzuneDatabase.Create(FPath);
  try
    Tx := Db.BeginWrite();
    try
      Cat := TSuzuneCatalog.Create(Tx);
      Def := Cat.CreateCollection('cancel');
      Col := TSuzuneCollection.Create(Tx, Cat, Def);
      for I := 1 to 100 do
        Col.InsertOne('{"n":' + IntToStr(I) + '}');
      Col.CreateIndex('n_idx', 'n');
      Tx.Commit();
    finally
      Tx.Rollback();
    end;

    Job := StartIndexRebuild(Db, 'cancel', 'n_idx', 1);
    Job.Cancel();
    Completed := Job.Wait();
    AssertTrue('cancelled job reports completed or cancelled',
      Job.Completed or Job.Canceled);
    AssertEquals('cancelled job no error', '', Job.ErrorMessage);
    AssertEquals('cancelled jobs unregistered', Int32(0),
      Int32(Db.ActiveBackgroundJobs));
    AssertTrue('cancelled def loaded', GetIndexDef(Db, 'cancel', 'n_idx',
      DefNow));
    AssertEquals('cancelled rebuild state cleared', Int64(0),
      DefNow.RebuildSessionId);
    AssertEquals('cancelled rebuild shadow cleared', Int64(0),
      Int64(DefNow.RebuildRootPage));
    Tx := Db.BeginRead();
    try
      Cat := TSuzuneCatalog.Create(Tx);
      AssertTrue('cancelled collection found',
        Cat.FindCollection('cancel', Def));
      Col := TSuzuneCollection.Create(Tx, Cat, Def);
      AssertEquals('cancelled collection intact', Int32(100),
        Int32(Col.Count('{}')));
      AssertEquals('cancelled index answers', Int32(1),
        Int32(Col.Count('{"n":50}')));
    finally
      Tx.Rollback();
    end;
    AssertTrue('cancel result consistent', Completed = Job.Completed);
  finally
    Db.Close();
  end;
end;

procedure TSuzuneOnlineTest.TestBackgroundRebuildAbortReportsFailure();
var
  Db: TSuzuneDatabase;
  Tx: TSuzuneTransaction;
  Cat: TSuzuneCatalog;
  Col: TSuzuneCollection;
  Def: TTableDef;
  DefBefore, DefNow: TIndexDef;
  Job: TSuzuneIndexRebuildJob;
  Token: Int64;
  I: Int;
  Poll: TEvent;
begin
  Db := TSuzuneDatabase.Create(FPath);
  try
    Tx := Db.BeginWrite();
    try
      Cat := TSuzuneCatalog.Create(Tx);
      Def := Cat.CreateCollection('bgabort');
      Col := TSuzuneCollection.Create(Tx, Cat, Def);
      for I := 1 to 50 do
        Col.InsertOne('{"_id":"x' + IntToStr(I) + '","n":' + IntToStr(I) + '}');
      Col.CreateIndex('n_idx', 'n');
      Tx.Commit();
    finally
      Tx.Rollback();
    end;

    AssertTrue('abort target def loaded', GetIndexDef(Db, 'bgabort',
      'n_idx', DefBefore));
    // A 20 ms inter-batch pause gives the poll below a wide, deterministic
    // window to abort while the job is active.
    Job := StartIndexRebuild(Db, 'bgabort', 'n_idx', 1, 20);

    // Wait until the job has registered active state, then abort it.
    Token := 0;
    Poll := TEvent.Create(True, False);
    for I := 1 to 5000 do
    begin
      if GetIndexDef(Db, 'bgabort', 'n_idx', DefNow) and
         (DefNow.RebuildSessionId <> 0) then
      begin
        Token := DefNow.RebuildToken;
        Break;
      end;
      if Job.Finished then
        Break;
      Poll.WaitFor(1);
    end;
    if Token = 0 then
    begin
      Job.Wait();
      AssertTrue('background rebuild became active before abort', False);
      Exit;
    end;

    AbortOnlineIndexRebuild(Db, 'bgabort', 'n_idx', Token);
    AssertFalse('aborted job reports failure', Job.Wait());
    AssertFalse('aborted job not completed', Job.Completed);
    AssertTrue('aborted job has error', Job.ErrorMessage <> '');
    AssertEquals('aborted jobs unregistered', Int32(0),
      Int32(Db.ActiveBackgroundJobs));

    AssertTrue('aborted job def loaded', GetIndexDef(Db, 'bgabort',
      'n_idx', DefNow));
    AssertEquals('aborted job session cleared', Int64(0),
      DefNow.RebuildSessionId);
    AssertEquals('aborted job token cleared', Int64(0),
      DefNow.RebuildToken);
    AssertEquals('aborted job root kept', Int64(DefBefore.RootPage),
      Int64(DefNow.RootPage));
    AssertEquals('aborted job encoding kept',
      Int32(DefBefore.EncodingVersion), Int32(DefNow.EncodingVersion));

    Tx := Db.BeginRead();
    try
      Cat := TSuzuneCatalog.Create(Tx);
      AssertTrue('aborted job collection found',
        Cat.FindCollection('bgabort', Def));
      Col := TSuzuneCollection.Create(Tx, Cat, Def);
      AssertEquals('aborted job collection intact', Int32(50),
        Int32(Col.Count('{}')));
      AssertEquals('aborted job old index answers', Int32(1),
        Int32(Col.Count('{"n":50}')));
    finally
      Tx.Rollback();
    end;
  finally
    Db.Close();
  end;
end;

procedure TSuzuneOnlineTest.TestBackgroundDropReportsFailure();
var
  Db: TSuzuneDatabase;
  Tx: TSuzuneTransaction;
  Cat: TSuzuneCatalog;
  Col: TSuzuneCollection;
  Def: TTableDef;
  DefNow: TIndexDef;
  Job: TSuzuneIndexRebuildJob;
  Token: Int64;
  I: Int;
  Poll: TEvent;
begin
  Db := TSuzuneDatabase.Create(FPath);
  try
    Tx := Db.BeginWrite();
    try
      Cat := TSuzuneCatalog.Create(Tx);
      Def := Cat.CreateCollection('bgdrop');
      Col := TSuzuneCollection.Create(Tx, Cat, Def);
      for I := 1 to 50 do
        Col.InsertOne('{"_id":"y' + IntToStr(I) + '","n":' + IntToStr(I) + '}');
      Col.CreateIndex('n_idx', 'n');
      Tx.Commit();
    finally
      Tx.Rollback();
    end;

    Job := StartIndexRebuild(Db, 'bgdrop', 'n_idx', 1, 20);
    Token := 0;
    Poll := TEvent.Create(True, False);
    for I := 1 to 5000 do
    begin
      if GetIndexDef(Db, 'bgdrop', 'n_idx', DefNow) and
         (DefNow.RebuildSessionId <> 0) then
      begin
        Token := DefNow.RebuildToken;
        Break;
      end;
      if Job.Finished then
        Break;
      Poll.WaitFor(1);
    end;
    if Token = 0 then
    begin
      Job.Wait();
      AssertTrue('drop test observed active rebuild', False);
      Exit;
    end;

    Tx := Db.BeginWrite();
    try
      Cat := TSuzuneCatalog.Create(Tx);
      AssertTrue('drop job collection found',
        Cat.FindCollection('bgdrop', Def));
      Col := TSuzuneCollection.Create(Tx, Cat, Def);
      AssertTrue('drop index during background job', Col.DropIndex('n_idx'));
      Tx.Commit();
    finally
      Tx.Rollback();
    end;

    AssertFalse('job reports failure after index drop', Job.Wait());
    AssertFalse('job not completed after index drop', Job.Completed);
    AssertTrue('job has error after index drop', Job.ErrorMessage <> '');
    AssertFalse('dropped index remains absent',
      GetIndexDef(Db, 'bgdrop', 'n_idx', DefNow));
    Tx := Db.BeginRead();
    try
      Cat := TSuzuneCatalog.Create(Tx);
      AssertTrue('post-drop-job collection found',
        Cat.FindCollection('bgdrop', Def));
      Col := TSuzuneCollection.Create(Tx, Cat, Def);
      AssertEquals('post-drop-job collection intact', Int32(50),
        Int32(Col.Count('{}')));
      AssertEquals('post-drop-job scan', '', Col.LastIndexUsed());
    finally
      Tx.Rollback();
    end;
  finally
    Db.Close();
  end;
end;

procedure TSuzuneOnlineTest.TestBackgroundJobCloseGuard();
var
  Db: TSuzuneDatabase;
  Caught: Boolean;
begin
  Db := TSuzuneDatabase.Create(FPath);
  try
    Db.RegisterBackgroundJob();
    Caught := False;
    try
      Db.Close();
    except
      on E: ESuzuneStateError do Caught := True;
    end;
    AssertTrue('close refused while background job registered', Caught);
    AssertEquals('background job still registered', Int32(1),
      Int32(Db.ActiveBackgroundJobs));
    Db.UnregisterBackgroundJob();
    AssertEquals('background job unregistered', Int32(0),
      Int32(Db.ActiveBackgroundJobs));
  finally
    Db.Close();
  end;
end;

procedure TSuzuneOnlineTest.TestIndexCatalogFormatCompatibility();
var
  Db: TSuzuneDatabase;
  Tx: TSuzuneTransaction;
  Cat: TSuzuneCatalog;
  Col: TSuzuneCollection;
  Def: TTableDef;
  Defs: TIndexDefArray;
  Root, CatRoot: TPageNo;
  P: TPageBuffer;
  Payload: TPagePayload;
  Kind: TPageKind;
  IndexTree: TSuzuneBTree;
  Vals, KeyVals: TValueArray;
  Key: string;
  I: Int;
  Found7, Found8, Found11: TIndexDef;
begin
  Db := TSuzuneDatabase.Create(FPath);
  try
    Tx := Db.BeginWrite();
    try
      Cat := TSuzuneCatalog.Create(Tx);
      Def := Cat.CreateCollection('fmt');
      Col := TSuzuneCollection.Create(Tx, Cat, Def);
      Col.InsertOne('{"_id":"a","n":1,"active":true}');
      Col.CreateIndex('seed', 'n');
      Defs := Col.IndexDefinitions();
      Root := Defs[0].RootPage;
      AssertEquals('initial index token is zero', Int64(0),
        Defs[0].RebuildToken);

      Kind := Tx.ReadPage(1, P);
      AssertTrue('catalog page is data', Kind = pkData);
      ExtractPayload(P, Payload);
      CatRoot := ReadUInt32LE(Payload, 4);
      AssertTrue('index catalog root exists', CatRoot <> 0);
      IndexTree := TSuzuneBTree.Create(Tx, CatRoot);

      // 7+N definition (encoding but no filter/rebuild fields).
      SetLength(KeyVals, 2);
      KeyVals[0] := TextValue('fmt');
      KeyVals[1] := TextValue('old7');
      Key := EncodeValues(KeyVals);
      SetLength(Vals, 8);
      Vals[0] := TextValue('old7');
      Vals[1] := TextValue('fmt');
      Vals[2] := IntValue(1);
      Vals[3] := IntValue(0);
      Vals[4] := IntValue(Int64(Root));
      Vals[5] := TextValue('n');
      Vals[6] := IntValue(0);
      Vals[7] := IntValue(IndexEncodingExact);
      IndexTree.Put(Key, EncodeValues(Vals));

      // 8+N definition (encoding and filter, no rebuild fields).
      KeyVals[1] := TextValue('old8');
      Key := EncodeValues(KeyVals);
      SetLength(Vals, 9);
      Vals[0] := TextValue('old8');
      Vals[1] := TextValue('fmt');
      Vals[2] := IntValue(1);
      Vals[3] := IntValue(0);
      Vals[4] := IntValue(Int64(Root));
      Vals[5] := TextValue('n');
      Vals[6] := IntValue(0);
      Vals[7] := IntValue(IndexEncodingExact);
      Vals[8] := TextValue('{"active":true}');
      IndexTree.Put(Key, EncodeValues(Vals));

      // 11+N definition (rebuild state but no token field).
      KeyVals[1] := TextValue('old11');
      Key := EncodeValues(KeyVals);
      SetLength(Vals, 12);
      Vals[0] := TextValue('old11');
      Vals[1] := TextValue('fmt');
      Vals[2] := IntValue(1);
      Vals[3] := IntValue(0);
      Vals[4] := IntValue(Int64(Root));
      Vals[5] := TextValue('n');
      Vals[6] := IntValue(0);
      Vals[7] := IntValue(IndexEncodingExact);
      Vals[8] := TextValue('');
      Vals[9] := IntValue(0);
      Vals[10] := TextValue('');
      Vals[11] := IntValue(0);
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
      AssertTrue('format collection found', Cat.FindCollection('fmt', Def));
      Col := TSuzuneCollection.Create(Tx, Cat, Def);
      Defs := Col.IndexDefinitions();
      AssertEquals('format definition count', Int32(4),
        Int32(Length(Defs)));
      for I := 0 to High(Defs) do
        if Defs[I].Name = 'old7' then
          Found7 := Defs[I]
        else if Defs[I].Name = 'old8' then
          Found8 := Defs[I]
        else if Defs[I].Name = 'old11' then
          Found11 := Defs[I];
      AssertEquals('7+N encoding decoded', Int32(IndexEncodingExact),
        Int32(Found7.EncodingVersion));
      AssertEquals('7+N filter defaults empty', '', Found7.Filter);
      AssertEquals('8+N encoding decoded', Int32(IndexEncodingExact),
        Int32(Found8.EncodingVersion));
      AssertEquals('8+N filter decoded', '{"active":true}',
        Found8.Filter);
      AssertEquals('11+N session decoded', Int64(0),
        Found11.RebuildSessionId);
      AssertEquals('11+N missing token defaults zero', Int64(0),
        Found11.RebuildToken);
    finally
      Tx.Rollback();
    end;
  finally
    Db.Close();
  end;
end;

initialization
  RegisterTest(TSuzuneOnlineTest);

end.
