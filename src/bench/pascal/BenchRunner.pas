program BenchRunner;

// SuzuDB benchmark runner.
//
// This is a developer tool, not part of the shipped library or test suite.
// It creates a temporary database, seeds a collection, and reports simple
// throughput numbers for common read and write operations. Results are
// indicative only; use the same machine, build mode and options when
// comparing before/after runs.
//
// Run through `./build.sh bench [options]`.

uses
  SysUtils, DateUtils,
  Suzune.Errors, Suzune.Database, Suzune.Catalog, Suzune.Collection;

const
  DefaultDocs = 300;
  SeedBatchSize = 100;
  InsertTxOps = 40;
  FindIdOps = 150;
  FindIndexOps = 150;
  ScanOps = 20;
  CountOps = 100;
  RangeSortLimitOps = 20;
  UpdateIdOps = 50;

var
  BenchPath: string;
  BenchDocs: Int;
  CacheBytesOverride: Int64;
  KeepDatabase: Boolean;

function ElapsedMs(AStartNs: Int64): Int64;
begin
  Result := (InstantNow().Nanoseconds - AStartNs) div 1000000;
end;

function RatePerSecond(AOps: Int; AElapsedMs: Int64): Int64;
begin
  if AElapsedMs <= 0 then
    Result := 0
  else
    Result := (Int64(AOps) * 1000) div AElapsedMs;
end;

procedure DeleteIfExists(const APath: string);
begin
  if FileExists(APath) then
    DeleteFile(APath);
end;

procedure DeleteBenchFiles();
begin
  DeleteIfExists(BenchPath);
  DeleteIfExists(BenchPath + '-wal');
end;

function MakeDoc(AIndex: Int): string;
var
  Age: Int;
  Category: string;
begin
  Age := 18 + (AIndex mod 50);
  case AIndex mod 3 of
    0: Category := 'alpha';
    1: Category := 'beta';
  else
    Category := 'gamma';
  end;
  Result := '{"_id":"d' + IntToStr(AIndex) + '","age":' + IntToStr(Age) +
    ',"name":"name' + IntToStr(AIndex) + '","category":"' + Category + '"}';
end;

function AcquireCollection(ATx: TSuzuneTransaction): TSuzuneCollection;
var
  Cat: TSuzuneCatalog;
  Def: TTableDef;
begin
  Cat := TSuzuneCatalog.Create(ATx);
  if not Cat.FindCollection('bench', Def) then
    raise ESuzuneError.Create('benchmark collection is missing');
  Result := TSuzuneCollection.Create(ATx, Cat, Def);
end;

procedure SeedBench(ADb: TSuzuneDatabase; ADocs: Int);
var
  BatchStart, BatchEnd, I: Int;
  Tx: TSuzuneTransaction;
  Cat: TSuzuneCatalog;
  Def: TTableDef;
  Col: TSuzuneCollection;
begin
  BatchStart := 0;
  while BatchStart < ADocs do
  begin
    BatchEnd := BatchStart + SeedBatchSize;
    if BatchEnd > ADocs then
      BatchEnd := ADocs;
    Tx := ADb.BeginWrite();
    try
      if BatchStart = 0 then
      begin
        Cat := TSuzuneCatalog.Create(Tx);
        Def := Cat.CreateCollection('bench');
        Col := TSuzuneCollection.Create(Tx, Cat, Def);
      end
      else
        Col := AcquireCollection(Tx);
      for I := BatchStart to BatchEnd - 1 do
        Col.InsertOne(MakeDoc(I));
      Tx.Commit();
    finally
      Tx.Rollback();
    end;
    BatchStart := BatchEnd;
  end;

  Tx := ADb.BeginWrite();
  try
    Col := AcquireCollection(Tx);
    Col.CreateIndex('age_idx', 'age');
    Tx.Commit();
  finally
    Tx.Rollback();
  end;
end;

procedure RunFindId(ADb: TSuzuneDatabase; ADocs, AOPS: Int;
  out AElapsedMs: Int64; out AProcessed: Int);
var
  I, Idx: Int;
  StartNs: Int64;
  Tx: TSuzuneTransaction;
  Col: TSuzuneCollection;
  Raw: string;
begin
  StartNs := InstantNow().Nanoseconds;
  AProcessed := 0;
  for I := 0 to AOPS - 1 do
  begin
    Idx := I mod ADocs;
    Tx := ADb.BeginRead();
    try
      Col := AcquireCollection(Tx);
      if Col.FindOne('{"_id":"d' + IntToStr(Idx) + '"}', Raw) then
        Inc(AProcessed);
    finally
      Tx.Rollback();
    end;
  end;
  AElapsedMs := ElapsedMs(StartNs);
end;

procedure RunFindIndex(ADb: TSuzuneDatabase; ADocs, AOPS: Int;
  out AElapsedMs: Int64; out AProcessed: Int);
var
  I, Age, Returned: Int;
  StartNs: Int64;
  Tx: TSuzuneTransaction;
  Col: TSuzuneCollection;
  Cursor: TSuzuneDocumentCursor;
  Raw: string;
begin
  StartNs := InstantNow().Nanoseconds;
  AProcessed := 0;
  for I := 0 to AOPS - 1 do
  begin
    Age := 18 + ((I mod ADocs) mod 50);
    Returned := 0;
    Tx := ADb.BeginRead();
    try
      Col := AcquireCollection(Tx);
      Cursor := Col.Find('{"age":' + IntToStr(Age) + '}');
      while Cursor.Next(Raw) do
        Inc(Returned);
    finally
      Tx.Rollback();
    end;
    if Returned = 0 then
      raise ESuzuneError.Create('indexed lookup returned no documents');
    Inc(AProcessed, Returned);
  end;
  AElapsedMs := ElapsedMs(StartNs);
end;

procedure RunScan(ADb: TSuzuneDatabase; ADocs, AOPS: Int;
  out AElapsedMs: Int64; out AProcessed: Int);
var
  I, Found: Int;
  StartNs: Int64;
  Tx: TSuzuneTransaction;
  Col: TSuzuneCollection;
  Cursor: TSuzuneDocumentCursor;
  Raw: string;
begin
  StartNs := InstantNow().Nanoseconds;
  AProcessed := 0;
  for I := 0 to AOPS - 1 do
  begin
    Found := 0;
    Tx := ADb.BeginRead();
    try
      Col := AcquireCollection(Tx);
      Cursor := Col.Find('{}');
      while Cursor.Next(Raw) do
        Inc(Found);
    finally
      Tx.Rollback();
    end;
    if Found <> ADocs then
      raise ESuzuneError.Create('full scan returned ' + IntToStr(Found) +
        ' documents, expected ' + IntToStr(ADocs));
    Inc(AProcessed, Found);
  end;
  AElapsedMs := ElapsedMs(StartNs);
end;

procedure RunCount(ADb: TSuzuneDatabase; ADocs, AOPS: Int;
  out AElapsedMs: Int64; out AProcessed: Int);
var
  I, N: Int;
  StartNs: Int64;
  Tx: TSuzuneTransaction;
  Col: TSuzuneCollection;
begin
  StartNs := InstantNow().Nanoseconds;
  AProcessed := 0;
  for I := 0 to AOPS - 1 do
  begin
    Tx := ADb.BeginRead();
    try
      Col := AcquireCollection(Tx);
      N := Col.Count('{}');
    finally
      Tx.Rollback();
    end;
    if N <> ADocs then
      raise ESuzuneError.Create('count returned ' + IntToStr(N) +
        ', expected ' + IntToStr(ADocs));
    Inc(AProcessed);
  end;
  AElapsedMs := ElapsedMs(StartNs);
end;

procedure RunRangeSortLimit(ADb: TSuzuneDatabase; ADocs, AOPS: Int;
  out AElapsedMs: Int64; out AProcessed: Int);
var
  I, Found, MaxAge, RangeMin: Int;
  StartNs: Int64;
  Tx: TSuzuneTransaction;
  Col: TSuzuneCollection;
  Cursor: TSuzuneDocumentCursor;
  Raw: string;
begin
  MaxAge := 18 + ((ADocs - 1) mod 50);
  if ADocs >= 50 then
    RangeMin := 60
  else
    RangeMin := 18 + ((MaxAge - 18 + 1) div 2);
  StartNs := InstantNow().Nanoseconds;
  AProcessed := 0;
  for I := 0 to AOPS - 1 do
  begin
    Found := 0;
    Tx := ADb.BeginRead();
    try
      Col := AcquireCollection(Tx);
      Cursor := Col.Find('{"age":{"$gte":' + IntToStr(RangeMin) + '}}').
        Sort('{"age":-1,"_id":1}').Limit(20);
      while Cursor.Next(Raw) do
        Inc(Found);
    finally
      Tx.Rollback();
    end;
    if Found = 0 then
      raise ESuzuneError.Create('range query returned no documents');
    Inc(AProcessed, Found);
  end;
  AElapsedMs := ElapsedMs(StartNs);
end;

procedure RunUpdateId(ADb: TSuzuneDatabase; ADocs, AOPS: Int;
  out AElapsedMs: Int64; out AProcessed: Int);
var
  I, Idx: Int;
  StartNs: Int64;
  Tx: TSuzuneTransaction;
  Col: TSuzuneCollection;
begin
  StartNs := InstantNow().Nanoseconds;
  AProcessed := 0;
  for I := 0 to AOPS - 1 do
  begin
    Idx := I mod ADocs;
    Tx := ADb.BeginWrite();
    try
      Col := AcquireCollection(Tx);
      if Col.UpdateOne('{"_id":"d' + IntToStr(Idx) + '"}',
        '{"$inc":{"age":1}}') then
        Inc(AProcessed);
      Tx.Commit();
    finally
      Tx.Rollback();
    end;
  end;
  AElapsedMs := ElapsedMs(StartNs);
end;

procedure RunInsertTx(ADb: TSuzuneDatabase; AOPS: Int;
  out AElapsedMs: Int64; out AProcessed: Int);
var
  I: Int;
  StartNs: Int64;
  Tx: TSuzuneTransaction;
  Col: TSuzuneCollection;
  Stored: string;
begin
  StartNs := InstantNow().Nanoseconds;
  AProcessed := 0;
  for I := 0 to AOPS - 1 do
  begin
    Tx := ADb.BeginWrite();
    try
      Col := AcquireCollection(Tx);
      Stored := Col.InsertOne('{"_id":"ins' + IntToStr(I) +
        '","age":' + IntToStr(18 + (I mod 50)) + ',"name":"inserted"}');
      if Stored = '' then
        raise ESuzuneError.Create('insert returned no document');
      Tx.Commit();
    finally
      Tx.Rollback();
    end;
    Inc(AProcessed);
  end;
  AElapsedMs := ElapsedMs(StartNs);
end;

procedure PrintResult(ADb: TSuzuneDatabase; const AName: string;
  AOps: Int; AElapsedMs: Int64; AProcessed: Int;
  AHitsBefore, AMissesBefore, AEvictionsBefore: Int64;
  const ANote: string);
begin
  WriteLn(AName, ' | ops=', AOps, ' | elapsed_ms=', AElapsedMs,
    ' | ops_per_sec=', RatePerSecond(AOps, AElapsedMs),
    ' | cache_hits=', ADb.CacheHits - AHitsBefore,
    ' | cache_misses=', ADb.CacheMisses - AMissesBefore,
    ' | cache_evictions=', ADb.CacheEvictions - AEvictionsBefore,
    ' | processed=', AProcessed, ' | ', ANote);
end;

procedure RunBenchmark();
var
  Opts: TSuzuneDatabaseOptions;
  Db: TSuzuneDatabase;
  SetupNs: Int64;
  SetupMs, Elapsed: Int64;
  Processed, Ok: Int;
  WalBefore, WalAfter: Int64;
  Hits0, Misses0, Evictions0: Int64;
begin
  DeleteBenchFiles();
  Opts := DefaultDatabaseOptions();
  if CacheBytesOverride >= 0 then
    Opts.CacheBytes := CacheBytesOverride;
  Db := TSuzuneDatabase.CreateWithOptions(BenchPath, Opts);
  try
    WriteLn('SuzuDB benchmark | docs=', BenchDocs, ' | cache_bytes=',
      Opts.CacheBytes, ' | path=', BenchPath);
    SetupNs := InstantNow().Nanoseconds;
    SeedBench(Db, BenchDocs);
    SetupMs := ElapsedMs(SetupNs);
    WriteLn('setup | docs=', BenchDocs, ' | elapsed_ms=', SetupMs,
      ' | docs_per_sec=', RatePerSecond(BenchDocs, SetupMs),
      ' | cache_hits=', Db.CacheHits, ' | cache_misses=', Db.CacheMisses);

    Hits0 := Db.CacheHits;
    Misses0 := Db.CacheMisses;
    Evictions0 := Db.CacheEvictions;
    RunFindId(Db, BenchDocs, FindIdOps, Elapsed, Processed);
    PrintResult(Db, 'find_id', FindIdOps, Elapsed, Processed,
      Hits0, Misses0, Evictions0, 'matched=' + IntToStr(Processed));

    Hits0 := Db.CacheHits;
    Misses0 := Db.CacheMisses;
    Evictions0 := Db.CacheEvictions;
    RunFindIndex(Db, BenchDocs, FindIndexOps, Elapsed, Processed);
    PrintResult(Db, 'find_index', FindIndexOps, Elapsed, Processed,
      Hits0, Misses0, Evictions0,
      'documents_returned=' + IntToStr(Processed));

    Hits0 := Db.CacheHits;
    Misses0 := Db.CacheMisses;
    Evictions0 := Db.CacheEvictions;
    RunScan(Db, BenchDocs, ScanOps, Elapsed, Processed);
    PrintResult(Db, 'scan_all', ScanOps, Elapsed, Processed,
      Hits0, Misses0, Evictions0,
      'documents_returned=' + IntToStr(Processed));

    Hits0 := Db.CacheHits;
    Misses0 := Db.CacheMisses;
    Evictions0 := Db.CacheEvictions;
    RunCount(Db, BenchDocs, CountOps, Elapsed, Processed);
    PrintResult(Db, 'count_all', CountOps, Elapsed, Processed,
      Hits0, Misses0, Evictions0, 'counts=' + IntToStr(Processed));

    Hits0 := Db.CacheHits;
    Misses0 := Db.CacheMisses;
    Evictions0 := Db.CacheEvictions;
    RunRangeSortLimit(Db, BenchDocs, RangeSortLimitOps, Elapsed,
      Processed);
    PrintResult(Db, 'range_sort_limit', RangeSortLimitOps, Elapsed,
      Processed, Hits0, Misses0, Evictions0,
      'documents_returned=' + IntToStr(Processed));

    Hits0 := Db.CacheHits;
    Misses0 := Db.CacheMisses;
    Evictions0 := Db.CacheEvictions;
    RunUpdateId(Db, BenchDocs, UpdateIdOps, Elapsed, Processed);
    PrintResult(Db, 'update_id', UpdateIdOps, Elapsed, Processed,
      Hits0, Misses0, Evictions0, 'updated=' + IntToStr(Processed));

    Hits0 := Db.CacheHits;
    Misses0 := Db.CacheMisses;
    Evictions0 := Db.CacheEvictions;
    RunInsertTx(Db, InsertTxOps, Elapsed, Processed);
    PrintResult(Db, 'insert_tx', InsertTxOps, Elapsed, Processed,
      Hits0, Misses0, Evictions0, 'inserted=' + IntToStr(Processed));

    WalBefore := Db.WalBytes;
    SetupNs := InstantNow().Nanoseconds;
    Ok := 0;
    if Db.Checkpoint() then
      Ok := 1;
    Elapsed := ElapsedMs(SetupNs);
    WalAfter := Db.WalBytes;
    WriteLn('checkpoint | elapsed_ms=', Elapsed, ' | result=', Ok,
      ' | wal_before=', WalBefore, ' | wal_after=', WalAfter,
      ' | checkpoint_count=', Db.CheckpointCount);
  finally
    Db.Close();
  end;
end;

procedure ParseArgs();
var
  I: Int;
  Arg, Value: string;
begin
  if Copy(GetCurrentDir(), Length(GetCurrentDir()) - 1, 1) =
     DirectorySeparator then
    BenchPath := GetCurrentDir() + 'target' + DirectorySeparator +
      'suzune-bench-' + IntToStr(GetProcessID()) + '.db'
  else
    BenchPath := GetCurrentDir() + DirectorySeparator + 'target' +
      DirectorySeparator + 'suzune-bench-' + IntToStr(GetProcessID()) + '.db';
  BenchDocs := DefaultDocs;
  CacheBytesOverride := -1;
  KeepDatabase := False;
  I := 1;
  while I <= ParamCount() do
  begin
    Arg := ParamStr(I);
    if Arg = '--docs' then
    begin
      Inc(I);
      if I > ParamCount() then
        raise ESuzuneError.Create('--docs requires a value');
      BenchDocs := StrToIntDef(ParamStr(I), 0);
    end
    else if Arg = '--cache-bytes' then
    begin
      Inc(I);
      if I > ParamCount() then
        raise ESuzuneError.Create('--cache-bytes requires a value');
      CacheBytesOverride := StrToInt64Def(ParamStr(I), -2);
      if CacheBytesOverride = -2 then
        raise ESuzuneError.Create('--cache-bytes requires an integer');
    end
    else if Arg = '--path' then
    begin
      Inc(I);
      if I > ParamCount() then
        raise ESuzuneError.Create('--path requires a value');
      Value := ParamStr(I);
      if Trim(Value) = '' then
        raise ESuzuneError.Create('--path must not be empty');
      BenchPath := Value;
    end
    else if Arg = '--keep' then
      KeepDatabase := True
    else
      raise ESuzuneError.Create('unknown benchmark option: ' + Arg);
    Inc(I);
  end;
  if BenchDocs <= 0 then
    raise ESuzuneError.Create('--docs must be positive');
end;

var
  ExitCode: Int;
begin
  ExitCode := 0;
  try
    ParseArgs();
    try
      RunBenchmark();
    except
      on E: Exception do
      begin
        WriteLn('benchmark failed: ', E.ClassName, ': ', E.Message);
        ExitCode := 1;
      end;
    end;
  finally
    if not KeepDatabase then
      DeleteBenchFiles();
  end;
  if KeepDatabase then
    WriteLn('kept database at ', BenchPath);
  Halt(ExitCode);
end.
