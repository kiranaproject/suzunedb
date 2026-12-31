unit Suzune.Cache.Test;

// Tests for the snapshot-aware in-memory page cache.

interface

uses
  SysUtils, blaise.testing,
  Suzune.Types, Suzune.Page, Suzune.Errors, Suzune.Database;

type
  TSuzuneCacheTest = class(TTestCase)
  private
    FPath: string;
    FWalPath: string;
    procedure DeleteDatabaseFiles();
    function CacheOptions(ABytes: Int64): TSuzuneDatabaseOptions;
    function ReadOnlyOptions(ABytes: Int64): TSuzuneDatabaseOptions;
    function AllocatePage(ADb: TSuzuneDatabase): TPageNo;
    procedure WritePage(ADb: TSuzuneDatabase; APageNo: TPageNo; AValue: Byte);
    function ReadPage(ADb: TSuzuneDatabase; APageNo: TPageNo): Byte;
    function ReadPageIn(ATx: TSuzuneTransaction; APageNo: TPageNo): Byte;
  protected
    procedure SetUp(); override;
    procedure TearDown(); override;
  published
    procedure TestCacheHitsMissesAndDisable();
    procedure TestCacheSnapshotIsolation();
    procedure TestCacheCheckpointInvalidation();
    procedure TestCacheEviction();
    procedure TestCacheReadOnly();
    procedure TestCacheRollbackInvisibility();
  end;

implementation

procedure TSuzuneCacheTest.SetUp();
begin
  FPath := GetCurrentDir() + DirectorySeparator + 'suzune_cache_test_' +
    IntToStr(GetProcessID()) + '.db';
  FWalPath := FPath + '-wal';
  DeleteDatabaseFiles();
end;

procedure TSuzuneCacheTest.TearDown();
begin
  DeleteDatabaseFiles();
end;

procedure TSuzuneCacheTest.DeleteDatabaseFiles();
begin
  if FileExists(FPath) then
    DeleteFile(FPath);
  if FileExists(FWalPath) then
    DeleteFile(FWalPath);
end;

function TSuzuneCacheTest.CacheOptions(ABytes: Int64): TSuzuneDatabaseOptions;
begin
  Result := DefaultDatabaseOptions();
  Result.CacheBytes := ABytes;
end;

function TSuzuneCacheTest.ReadOnlyOptions(
  ABytes: Int64): TSuzuneDatabaseOptions;
begin
  Result := DefaultDatabaseOptions();
  Result.ReadOnly := True;
  Result.CreateIfMissing := False;
  Result.BusyTimeoutMs := 0;
  Result.CacheBytes := ABytes;
end;

function TSuzuneCacheTest.AllocatePage(ADb: TSuzuneDatabase): TPageNo;
var
  Tx: TSuzuneTransaction;
begin
  Tx := ADb.BeginWrite();
  try
    Result := Tx.AllocatePage();
    Tx.Commit();
  finally
    Tx.Rollback();
  end;
end;

procedure TSuzuneCacheTest.WritePage(ADb: TSuzuneDatabase;
  APageNo: TPageNo; AValue: Byte);
var
  Tx: TSuzuneTransaction;
  Buf: TPageBuffer;
  Payload: TPagePayload;
begin
  FillByte(Payload, SizeOf(Payload), AValue);
  MakeDataPage(Buf, APageNo, Payload);
  Tx := ADb.BeginWrite();
  try
    Tx.WritePage(APageNo, Buf);
    Tx.Commit();
  finally
    Tx.Rollback();
  end;
end;

function TSuzuneCacheTest.ReadPage(ADb: TSuzuneDatabase;
  APageNo: TPageNo): Byte;
var
  Tx: TSuzuneTransaction;
  Buf: TPageBuffer;
  Payload: TPagePayload;
begin
  Tx := ADb.BeginRead();
  try
    Tx.ReadPage(APageNo, Buf);
    ExtractPayload(Buf, Payload);
    Result := Payload[0];
  finally
    Tx.Rollback();
  end;
end;

function TSuzuneCacheTest.ReadPageIn(ATx: TSuzuneTransaction;
  APageNo: TPageNo): Byte;
var
  Buf: TPageBuffer;
  Payload: TPagePayload;
begin
  ATx.ReadPage(APageNo, Buf);
  ExtractPayload(Buf, Payload);
  Result := Payload[0];
end;

procedure TSuzuneCacheTest.TestCacheHitsMissesAndDisable();
var
  Db: TSuzuneDatabase;
begin
  Db := TSuzuneDatabase.CreateWithOptions(FPath,
    CacheOptions(64 * 1024));
  try
    WritePage(Db, 1, 11);
    AssertEquals('first cached read', Int32(11), Int32(ReadPage(Db, 1)));
    AssertTrue('cache recorded misses', Db.CacheMisses > 0);
    AssertEquals('second cached read', Int32(11), Int32(ReadPage(Db, 1)));
    AssertTrue('second read hit the cache', Db.CacheHits > 0);
    AssertTrue('cache holds pages', Db.CachePages > 0);
    AssertEquals('evictions absent with roomy budget', Int64(0),
      Db.CacheEvictions);
  finally
    Db.Close();
  end;
  AssertEquals('cache stats reset after close', Int32(0),
    Int32(Db.CacheHits));
  AssertEquals('cache pages reset after close', Int32(0),
    Int32(Db.CachePages));

  // Disabled cache: reads still work and diagnostics stay zero.
  Db := TSuzuneDatabase.CreateWithOptions(FPath, CacheOptions(0));
  try
    AssertEquals('cache-disabled read', Int32(11), Int32(ReadPage(Db, 1)));
    AssertEquals('cache-disabled read again', Int32(11),
      Int32(ReadPage(Db, 1)));
    AssertEquals('no hits when disabled', Int64(0), Db.CacheHits);
    AssertEquals('no misses when disabled', Int64(0), Db.CacheMisses);
    AssertEquals('no pages when disabled', Int32(0), Int32(Db.CachePages));
    AssertEquals('no evictions when disabled', Int64(0),
      Db.CacheEvictions);
  finally
    Db.Close();
  end;
end;

procedure TSuzuneCacheTest.TestCacheSnapshotIsolation();
var
  Db: TSuzuneDatabase;
  P2: TPageNo;
  S1: TSuzuneTransaction;
begin
  Db := TSuzuneDatabase.CreateWithOptions(FPath, CacheOptions(64 * 1024));
  try
    P2 := AllocatePage(Db);
    WritePage(Db, 1, 10);
    WritePage(Db, P2, 20);
    // Move both pages to the main file so this test covers main-page cache
    // entries as well as WAL-frame entries.
    AssertTrue('initial checkpoint', Db.Checkpoint());

    S1 := Db.BeginRead();
    try
      AssertEquals('old snapshot sees main page 1', Int32(10),
        Int32(ReadPageIn(S1, 1)));
      AssertEquals('old snapshot sees main page 2', Int32(20),
        Int32(ReadPageIn(S1, P2)));
      // Old snapshot caches both main pages; writer updates them and commits.
      WritePage(Db, 1, 11);
      WritePage(Db, P2, 21);
      AssertEquals('old snapshot still sees page 1', Int32(10),
        Int32(ReadPageIn(S1, 1)));
      AssertEquals('old snapshot still sees page 2', Int32(20),
        Int32(ReadPageIn(S1, P2)));
      AssertEquals('new snapshot sees page 1', Int32(11),
        Int32(ReadPage(Db, 1)));
      AssertEquals('new snapshot sees page 2', Int32(21),
        Int32(ReadPage(Db, P2)));
    finally
      S1.Rollback();
    end;

    // WAL-frame cache keys: an old snapshot with older frames must not be
    // served pages from newer frames of the same pages.
    AssertTrue('checkpoint before WAL frame scenario', Db.Checkpoint());
    WritePage(Db, 1, 12);
    WritePage(Db, P2, 22);
    S1 := Db.BeginRead();
    try
      AssertEquals('WAL snapshot sees frame page 1', Int32(12),
        Int32(ReadPageIn(S1, 1)));
      AssertEquals('WAL snapshot sees frame page 2', Int32(22),
        Int32(ReadPageIn(S1, P2)));
      WritePage(Db, 1, 13);
      WritePage(Db, P2, 23);
      AssertEquals('WAL snapshot still sees page 1', Int32(12),
        Int32(ReadPageIn(S1, 1)));
      AssertEquals('WAL snapshot still sees page 2', Int32(22),
        Int32(ReadPageIn(S1, P2)));
      AssertEquals('new snapshot sees WAL page 1', Int32(13),
        Int32(ReadPage(Db, 1)));
      AssertEquals('new snapshot sees WAL page 2', Int32(23),
        Int32(ReadPage(Db, P2)));
    finally
      S1.Rollback();
    end;
  finally
    Db.Close();
  end;
end;

procedure TSuzuneCacheTest.TestCacheCheckpointInvalidation();
var
  Db: TSuzuneDatabase;
  P2: TPageNo;
begin
  Db := TSuzuneDatabase.CreateWithOptions(FPath, CacheOptions(64 * 1024));
  try
    P2 := AllocatePage(Db);
    WritePage(Db, P2, 20);
    AssertTrue('first checkpoint', Db.Checkpoint());
    AssertEquals('read main page after checkpoint', Int32(20),
      Int32(ReadPage(Db, P2)));   // caches main page 20

    WritePage(Db, P2, 21);
    AssertEquals('read WAL page 21', Int32(21), Int32(ReadPage(Db, P2)));
    AssertTrue('second checkpoint', Db.Checkpoint());   // must clear cache
    AssertEquals('read checkpointed page 21', Int32(21),
      Int32(ReadPage(Db, P2)));   // stale main cache would return 20

    WritePage(Db, P2, 22);        // new WAL frame index 0
    AssertEquals('read reused WAL frame index', Int32(22),
      Int32(ReadPage(Db, P2)));   // stale WAL cache would return 21
  finally
    Db.Close();
  end;
end;

procedure TSuzuneCacheTest.TestCacheEviction();
var
  Db: TSuzuneDatabase;
  P2, P3, P4: TPageNo;
begin
  Db := TSuzuneDatabase.CreateWithOptions(FPath,
    CacheOptions(Int64(2) * SuzunePageSize));
  try
    P2 := AllocatePage(Db);
    P3 := AllocatePage(Db);
    P4 := AllocatePage(Db);
    WritePage(Db, 1, 11);
    WritePage(Db, P2, 22);
    WritePage(Db, P3, 33);
    WritePage(Db, P4, 44);

    AssertEquals('read page 1', Int32(11), Int32(ReadPage(Db, 1)));
    AssertEquals('read page 2', Int32(22), Int32(ReadPage(Db, P2)));
    AssertEquals('read page 3', Int32(33), Int32(ReadPage(Db, P3)));
    AssertEquals('read page 4', Int32(44), Int32(ReadPage(Db, P4)));
    AssertTrue('cache bounded to two pages', Db.CachePages <= 2);
    AssertTrue('eviction occurred', Db.CacheEvictions > 0);
    AssertEquals('evicted page reread correctly', Int32(11),
      Int32(ReadPage(Db, 1)));
  finally
    Db.Close();
  end;
end;

procedure TSuzuneCacheTest.TestCacheReadOnly();
var
  Db: TSuzuneDatabase;
begin
  Db := TSuzuneDatabase.CreateWithOptions(FPath, CacheOptions(64 * 1024));
  try
    WritePage(Db, 1, 77);
  finally
    Db.Close();
  end;

  Db := TSuzuneDatabase.CreateWithOptions(FPath,
    ReadOnlyOptions(64 * 1024));
  try
    AssertEquals('read-only first read', Int32(77), Int32(ReadPage(Db, 1)));
    AssertEquals('read-only second read', Int32(77), Int32(ReadPage(Db, 1)));
    AssertTrue('read-only cache gets hits', Db.CacheHits > 0);
    AssertTrue('read-only cache records misses', Db.CacheMisses > 0);
  finally
    Db.Close();
  end;
end;

procedure TSuzuneCacheTest.TestCacheRollbackInvisibility();
var
  Db: TSuzuneDatabase;
  Tx: TSuzuneTransaction;
  Buf: TPageBuffer;
  Payload: TPagePayload;
begin
  Db := TSuzuneDatabase.CreateWithOptions(FPath, CacheOptions(64 * 1024));
  try
    WritePage(Db, 1, 10);
    AssertEquals('cache warmed with committed value', Int32(10),
      Int32(ReadPage(Db, 1)));

    FillByte(Payload, SizeOf(Payload), 20);
    MakeDataPage(Buf, 1, Payload);
    Tx := Db.BeginWrite();
    try
      Tx.WritePage(1, Buf);
      // The uncommitted value must be invisible and must not enter the cache.
      AssertEquals('uncommitted value invisible', Int32(10),
        Int32(ReadPage(Db, 1)));
    finally
      Tx.Rollback();
    end;
    AssertEquals('rolled back value invisible', Int32(10),
      Int32(ReadPage(Db, 1)));
    AssertEquals('committed value still present after restore',
      Int32(10), Int32(ReadPage(Db, 1)));
  finally
    Db.Close();
  end;
end;

initialization
  RegisterTest(TSuzuneCacheTest);

end.
