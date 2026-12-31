unit Suzune.Database;

// Suzune.Database
// ===============
// The transactional face of SuzuDB.
//
// TSuzuneDatabase is an in-process database environment shared per canonical
// database path. Open it once, then create any number of connection handles
// with OpenConnection (or use the database object as a legacy default
// connection). All connection handles on the same canonical path share one
// pager, one WAL, one writer lock and one snapshot timeline, so they see each
// other's committed transactions and are serialized by one writer at a time.
//
// A connection handle may be opened read-only, and carries its own busy
// timeout. Transactions belong to the connection that started them; closing a
// connection refuses while its own transactions are active, and the database
// refuses to close while connections or transactions are still open.
//
// Cross-process coordination uses an advisory whole-file lock on the main
// database file. A read-write environment holds an exclusive lock for its
// lifetime; a read-only environment holds a shared lock. Another process that
// wants an incompatible lock retries until its busy timeout expires and then
// raises ESuzuneBusyError.
//
// Checkpointing copies the latest committed WAL page images into the main
// database and resets the WAL. It needs a quiescent point: Checkpoint returns
// False while any transaction is active. AutoCheckpointBytes and
// CheckpointIntervalMs enable commit-triggered and background checkpointing;
// WalSizeLimitBytes bounds the WAL by forcing a checkpoint before a new write
// when the limit is reached.

interface

uses
  SysUtils, Classes, Generics.Collections, Security.Random, DateUtils,
  Suzune.Errors, Suzune.Types, Suzune.Page, Suzune.Pager, Suzune.Wal;

const
  // Default busy timeout used when an option does not choose one. A negative
  // value waits indefinitely, zero fails immediately, and a positive value
  // waits that many milliseconds before raising ESuzuneBusyError.
  DefaultBusyTimeoutMs = 5000;
  // Default in-memory page-cache budget. A page is 4096 bytes; the budget is
  // rounded down to whole pages when the environment is created.
  DefaultCacheBytes = 4 * 1024 * 1024;

type
  TSuzuneDatabase = class;
  TSuzuneConnection = class;
  TSuzuneTransaction = class;
  // Internal LRU cache of validated committed pages. Entries are keyed by
  // page number for main-file pages and by WAL frame index for WAL pages (the
  // two key domains are tagged apart in the Int64 key). The cache is guarded
  // by its own lock; database statistics accessors take FLock first and then
  // the cache lock, matching checkpoint invalidation's lock order.
  TSuzunePageCache = class
  private
    FLock: TCriticalSection;
    FEntries: TDictionary<Int64, Int>;
    FKeys: array of Int64;
    FImages: array of TPageBuffer;
    FKinds: array of TPageKind;
    FStamps: array of Int64;
    FCount: Int;
    FMaxPages: Int;
    FClock: Int64;
    FHits: Int64;
    FMisses: Int64;
    FEvictions: Int64;
    function GetHits(): Int64;
    function GetMisses(): Int64;
    function GetEvictions(): Int64;
    function GetPageCount(): Int;
  public
    constructor Create(AMaxPages: Int);
    function Lookup(AKey: Int64; var AImage: TPageBuffer;
      out AKind: TPageKind): Boolean;
    procedure Store(AKey: Int64; const AImage: TPageBuffer;
      AKind: TPageKind);
    procedure Clear();
    property Hits: Int64 read GetHits;
    property Misses: Int64 read GetMisses;
    property Evictions: Int64 read GetEvictions;
    property PageCount: Int read GetPageCount;
  end;

  // Environment-level options. These take effect when the environment is
  // created; later Create calls on an already-open canonical path share the
  // existing environment. ReadOnly must match the open environment.
  TSuzuneDatabaseOptions = record
    ReadOnly: Boolean;
    CreateIfMissing: Boolean;
    BusyTimeoutMs: Int;
    AutoCheckpointBytes: Int64;
    WalSizeLimitBytes: Int64;
    CheckpointIntervalMs: Int;
    // In-memory page-cache budget in bytes; 0 disables the cache. Rounded
    // down to whole pages when enabled; DefaultDatabaseOptions uses
    // DefaultCacheBytes (4 MiB).
    CacheBytes: Int64;
  end;

  // Per-connection options.
  TSuzuneConnectionOptions = record
    ReadOnly: Boolean;
    BusyTimeoutMs: Int;
  end;

  // A dirty page image held in a transaction's write set.
  TSuzunePageImage = class
  public
    Data: TPageBuffer;
  end;

  TSuzuneTransaction = class
  private
    FDatabase: TSuzuneDatabase;
    FConnection: TSuzuneConnection;
    FSnapshot: Int;
    FReadOnly: Boolean;
    FActive: Boolean;
    FMeta: TMetaPage;
    FDirty: TDictionary<Int64, TSuzunePageImage>;

    procedure CheckActive();
    procedure SetDirty(APageNo: TPageNo; const APage: TPageBuffer);
    procedure WriteMeta();
  public
    constructor Create(ADatabase: TSuzuneDatabase;
      AConnection: TSuzuneConnection; ASnapshot: Int; AReadOnly: Boolean);
    destructor Destroy(); override;

    // Read a page as of this transaction's snapshot. Page 0 is the meta
    // page; callers normally use MetaInfo for it.
    function ReadPage(APageNo: TPageNo; var APage: TPageBuffer): TPageKind;

    // Buffer a complete data page image. Only write transactions may call
    // this, and only for an allocated, non-meta, non-free page.
    procedure WritePage(APageNo: TPageNo; const APage: TPageBuffer);

    // Transactionally reserve a page. The page is zero-filled and marked
    // pkData in the write set.
    function AllocatePage(): TPageNo;

    // Transactionally return an allocated page to the free list.
    procedure FreePage(APageNo: TPageNo);

    // The transaction's current view of the meta page.
    function MetaInfo(): TMetaPage;

    // Publish (write transaction) or finish (read transaction).
    procedure Commit();
    procedure Rollback();

    property Snapshot: Int read FSnapshot;
    property ReadOnly: Boolean read FReadOnly;
    property Active: Boolean read FActive;
    property Database: TSuzuneDatabase read FDatabase;
    property Connection: TSuzuneConnection read FConnection;
  end;

  // One connection handle attached to a shared database environment. A
  // connection can be read-only and has its own busy timeout; its transactions
  // count towards its own lifetime and the environment's checkpoint barrier.
  TSuzuneConnection = class
  private
    FDatabase: TSuzuneDatabase;
    FOptions: TSuzuneConnectionOptions;
    FActiveTransactions: Int;
    FClosed: Boolean;
    function GetActiveTransactions(): Int;
    function GetClosed(): Boolean;
    function GetDatabase(): TSuzuneDatabase;
    function GetReadOnly(): Boolean;
    function GetBusyTimeoutMs(): Int;
  public
    constructor Create(ADatabase: TSuzuneDatabase;
      const AOptions: TSuzuneConnectionOptions); overload;
    constructor Create(ADatabase: TSuzuneDatabase); overload;
    destructor Destroy(); override;

    function BeginRead(): TSuzuneTransaction;
    function BeginWrite(): TSuzuneTransaction;
    function Checkpoint(): Boolean;
    procedure Close();

    property Database: TSuzuneDatabase read GetDatabase;
    property Options: TSuzuneConnectionOptions read FOptions;
    property ReadOnly: Boolean read GetReadOnly;
    property BusyTimeoutMs: Int read GetBusyTimeoutMs;
    property ActiveTransactions: Int read GetActiveTransactions;
    property Closed: Boolean read GetClosed;
  end;

  // Background checkpointer owned by a database environment.
  TSuzuneCheckpointThread = class(TThread)
  private
    [Weak] FDatabase: TSuzuneDatabase;
    FStop: TEvent;
    FIntervalMs: Int;
  protected
    procedure Execute(); override;
  public
    constructor Create(ADatabase: TSuzuneDatabase; AIntervalMs: Int);
    procedure Stop();
  end;

  TSuzuneDatabase = class
  private
    FPath: string;
    FPager: TSuzunePager;
    FWal: TSuzuneWal;
    FDatabaseId: UInt64;
    FWriterLock: TCriticalSection;
    FLock: TCriticalSection;
    FWaitEvent: TEvent;
    FActiveSnapshots: Int;
    FConnections: Int;
    FRefCount: Int;
    FBackgroundJobs: Int;
    FSessionId: Int64;
    FReadOnly: Boolean;
    FOptions: TSuzuneDatabaseOptions;
    FAutoCheckpointBytes: Int64;
    FWalSizeLimitBytes: Int64;
    FCheckpointIntervalMs: Int;
    FCheckpointCount: Int;
    FCheckpointThread: TSuzuneCheckpointThread;
    FCache: TSuzunePageCache;
    FClosed: Boolean;
    FClosing: Boolean;
    FCloseEvent: TEvent;

    constructor Init(const APath: string;
      const AOptions: TSuzuneDatabaseOptions);
    procedure EnterWriter(ATimeoutMs: Int);
    procedure LeaveWriter();
    function WaitForFileLock(AExclusive: Boolean;
      ATimeoutMs: Int): Boolean;
    function CheckpointLocked(): Boolean;
    procedure CloseResources();
    procedure ShutdownForFinalization();
    procedure StartCheckpointThreadOnly(AIntervalMs: Int);
    procedure StopCheckpointThreadOnly();
    procedure RunBackgroundCheckpoint();
    procedure MaybeAutoCheckpoint();
    function EnsureWalUnderLimit(): Boolean;
    function ReadPageAt(APageNo: TPageNo; ASnapshot: Int;
      var APage: TPageBuffer): TPageKind;
    procedure CommitDirty(ADirty: TDictionary<Int64, TSuzunePageImage>;
      ANewPageCount: TPageNo);
    function BeginReadInternal(AConnection: TSuzuneConnection):
      TSuzuneTransaction;
    function BeginWriteInternal(AConnection: TSuzuneConnection;
      ATimeoutMs: Int): TSuzuneTransaction;
    procedure EndTransaction(AConnection: TSuzuneConnection;
      AWasWrite: Boolean);
    function GetFrameCount(): Int;
    function GetWalBytes(): Int64;
    function GetActiveSnapshots(): Int;
    function GetConnectionCount(): Int;
    function GetActiveBackgroundJobs(): Int;
    function GetCheckpointCount(): Int;
    function GetReadOnly(): Boolean;
    function GetBackgroundCheckpointRunning(): Boolean;
    function GetCacheHits(): Int64;
    function GetCacheMisses(): Int64;
    function GetCacheEvictions(): Int64;
    function GetCachePages(): Int;
    function GetOptions(): TSuzuneDatabaseOptions;
    procedure SetAutoCheckpointBytes(AValue: Int64);
    procedure SetWalSizeLimitBytes(AValue: Int64);
    procedure SetCheckpointIntervalMs(AValue: Int);
  public
    // Acquire the in-process environment for APath, opening it if needed.
    // Create is a static factory so two calls for the same canonical path
    // return the same shared environment.
    static function Create(const APath: string;
      ACreateIfMissing: Boolean = True): TSuzuneDatabase; overload;
    static function CreateWithOptions(const APath: string;
      const AOptions: TSuzuneDatabaseOptions): TSuzuneDatabase; overload;
    destructor Destroy(); override;

    procedure Close();

    // Open a connection handle on this environment.
    function OpenConnection(): TSuzuneConnection; overload;
    function OpenConnection(const AOptions: TSuzuneConnectionOptions):
      TSuzuneConnection; overload;

    // Start a read-only transaction pinned to the latest committed snapshot.
    // Legacy default-connection entry point.
    function BeginRead(): TSuzuneTransaction; overload;

    // Start a write transaction. Blocks while another writer is active.
    // Legacy default-connection entry point; honors the environment busy
    // timeout.
    function BeginWrite(): TSuzuneTransaction; overload;

    // Copy the latest committed WAL pages to the main database and reset
    // the WAL. Returns False if transactions are still active.
    function Checkpoint(): Boolean;

    // Try to checkpoint without waiting for the writer lock.
    function TryCheckpoint(): Boolean;

    // Register/unregister an in-process background operation (for example a
    // background index rebuild). Close refuses to run while any such job is
    // registered, so a job must WaitFor/finish before closing the database.
    procedure RegisterBackgroundJob();
    procedure UnregisterBackgroundJob();
    // A fresh non-zero token used to identify one online index rebuild
    // attempt within a database session.
    function NewRebuildToken(): Int64;

    // Automatic/background checkpointing controls.
    procedure StartBackgroundCheckpoint(AIntervalMs: Int);
    procedure StopBackgroundCheckpoint();

    property Path: string read FPath;
    property FrameCount: Int read GetFrameCount;
    property WalBytes: Int64 read GetWalBytes;
    property ActiveSnapshots: Int read GetActiveSnapshots;
    property ConnectionCount: Int read GetConnectionCount;
    property WalSizeLimitBytes: Int64 read FWalSizeLimitBytes
      write SetWalSizeLimitBytes;
    property AutoCheckpointBytes: Int64 read FAutoCheckpointBytes
      write SetAutoCheckpointBytes;
    property CheckpointIntervalMs: Int read FCheckpointIntervalMs
      write SetCheckpointIntervalMs;
    property CheckpointCount: Int read GetCheckpointCount;
    // Page-cache diagnostics; zero when CacheBytes is 0 or after Close.
    property CacheHits: Int64 read GetCacheHits;
    property CacheMisses: Int64 read GetCacheMisses;
    property CacheEvictions: Int64 read GetCacheEvictions;
    property CachePages: Int read GetCachePages;
    property ReadOnly: Boolean read GetReadOnly;
    property Options: TSuzuneDatabaseOptions read GetOptions;
    property ActiveBackgroundJobs: Int read GetActiveBackgroundJobs;
    property BackgroundCheckpointRunning: Boolean
      read GetBackgroundCheckpointRunning;
    // A fresh non-zero identifier per open database instance. It tags
    // in-progress rebuild state so a later session can recognize orphans.
    property SessionId: Int64 read FSessionId;
  end;

function DefaultDatabaseOptions(): TSuzuneDatabaseOptions;
function DefaultConnectionOptions(): TSuzuneConnectionOptions;

implementation

{ ---- helpers -------------------------------------------------------------- }

function DefaultDatabaseOptions(): TSuzuneDatabaseOptions;
begin
  Result.ReadOnly := False;
  Result.CreateIfMissing := True;
  Result.BusyTimeoutMs := DefaultBusyTimeoutMs;
  Result.AutoCheckpointBytes := 0;
  Result.WalSizeLimitBytes := 0;
  Result.CheckpointIntervalMs := 0;
  Result.CacheBytes := DefaultCacheBytes;
end;

function DefaultConnectionOptions(): TSuzuneConnectionOptions;
begin
  Result.ReadOnly := False;
  Result.BusyTimeoutMs := DefaultBusyTimeoutMs;
end;

type
  TDbTimeSpec = record
    Sec: Int64;
    NSec: Int64;
  end;

function _ClockMonotonicId(): Int32; external name '_ClockMonotonicId';
function _SuzuneClockGetTime(AClockId: Int32; ATs: Pointer): Int32;
  external name 'clock_gettime';

function MonoMillis(): Int64;
var
  Ts: TDbTimeSpec;
begin
  Ts.Sec := 0;
  Ts.NSec := 0;
  _SuzuneClockGetTime(_ClockMonotonicId(), @Ts);
  Result := Ts.Sec * 1000 + Ts.NSec div 1000000;
end;

function CachePageBudget(ABytes: Int64): Int;
begin
  if ABytes <= 0 then
  begin
    Result := 0;
    Exit;
  end;
  Result := Int(ABytes div SuzunePageSize);
  if Result < 1 then
    Result := 1;
end;

function MainCacheKey(APageNo: TPageNo): Int64;
begin
  Result := Int64(APageNo) shl 1;
end;

function WalCacheKey(AFrameIndex: Int): Int64;
begin
  Result := (Int64(AFrameIndex) shl 1) or 1;
end;

{ ---- TSuzunePageCache ----------------------------------------------------- }

constructor TSuzunePageCache.Create(AMaxPages: Int);
begin
  inherited Create();
  FLock := TCriticalSection.Create();
  FEntries := TDictionary<Int64, Int>.Create();
  FCount := 0;
  FMaxPages := AMaxPages;
  if FMaxPages < 1 then
    FMaxPages := 1;
  FClock := 0;
  FHits := 0;
  FMisses := 0;
  FEvictions := 0;
end;

function TSuzunePageCache.GetHits(): Int64;
begin
  FLock.Enter();
  try
    Result := FHits;
  finally
    FLock.Leave();
  end;
end;

function TSuzunePageCache.GetMisses(): Int64;
begin
  FLock.Enter();
  try
    Result := FMisses;
  finally
    FLock.Leave();
  end;
end;

function TSuzunePageCache.GetEvictions(): Int64;
begin
  FLock.Enter();
  try
    Result := FEvictions;
  finally
    FLock.Leave();
  end;
end;

function TSuzunePageCache.GetPageCount(): Int;
begin
  FLock.Enter();
  try
    Result := FCount;
  finally
    FLock.Leave();
  end;
end;

function TSuzunePageCache.Lookup(AKey: Int64;
  var AImage: TPageBuffer; out AKind: TPageKind): Boolean;
var
  Slot: Int;
begin
  FLock.Enter();
  try
    if not FEntries.TryGetValue(AKey, Slot) then
    begin
      Inc(FMisses);
      AKind := pkData;
      Result := False;
      Exit;
    end;
    Inc(FClock);
    FStamps[Slot] := FClock;
    AImage := FImages[Slot];
    AKind := FKinds[Slot];
    Inc(FHits);
    Result := True;
  finally
    FLock.Leave();
  end;
end;

procedure TSuzunePageCache.Store(AKey: Int64;
  const AImage: TPageBuffer; AKind: TPageKind);
var
  Slot, I, NewCap, EvictSlot: Int;
  Oldest: Int64;
begin
  FLock.Enter();
  try
    if FEntries.TryGetValue(AKey, Slot) then
    begin
      FImages[Slot] := AImage;
      FKinds[Slot] := AKind;
      Inc(FClock);
      FStamps[Slot] := FClock;
      Exit;
    end;

    if FCount < FMaxPages then
    begin
      Slot := FCount;
      Inc(FCount);
    end
    else
    begin
      // Fixed-capacity slots: reuse the least-recently-used active slot.
      EvictSlot := 0;
      Oldest := FStamps[0];
      for I := 1 to FCount - 1 do
        if FStamps[I] < Oldest then
        begin
          Oldest := FStamps[I];
          EvictSlot := I;
        end;
      Slot := EvictSlot;
      FEntries.Remove(FKeys[Slot]);
      Inc(FEvictions);
    end;

    if Slot >= Length(FKeys) then
    begin
      NewCap := Length(FKeys) * 2;
      if NewCap = 0 then
        NewCap := 16;
      if NewCap > FMaxPages then
        NewCap := FMaxPages;
      if NewCap <= Slot then
        NewCap := Slot + 1;
      SetLength(FKeys, NewCap);
      SetLength(FImages, NewCap);
      SetLength(FKinds, NewCap);
      SetLength(FStamps, NewCap);
    end;

    FKeys[Slot] := AKey;
    FImages[Slot] := AImage;
    FKinds[Slot] := AKind;
    Inc(FClock);
    FStamps[Slot] := FClock;
    FEntries.Add(AKey, Slot);
  finally
    FLock.Leave();
  end;
end;

procedure TSuzunePageCache.Clear();
begin
  FLock.Enter();
  try
    FEntries.Clear();
    FCount := 0;
  finally
    FLock.Leave();
  end;
end;

{ ---- registry ------------------------------------------------------------- }

var
  EnvLock: TCriticalSection;
  Envs: TDictionary<string, TSuzuneDatabase>;
  Opening: TDictionary<string, TEvent>;
  FinalizeList: TList<TSuzuneDatabase>;
  FinalizeIndex: Int;

function CanonicalPath(const APath: string): string;
begin
  Result := ExpandFileName(APath);
end;

{ ---- TSuzuneTransaction --------------------------------------------------- }

constructor TSuzuneTransaction.Create(ADatabase: TSuzuneDatabase;
  AConnection: TSuzuneConnection; ASnapshot: Int; AReadOnly: Boolean);
var
  Buf: TPageBuffer;
  Kind: TPageKind;
begin
  inherited Create();
  FDatabase := ADatabase;
  FConnection := AConnection;
  FSnapshot := ASnapshot;
  FReadOnly := AReadOnly;
  // FActive is set only after construction succeeds. A raising constructor
  // still runs Destroy, and Rollback must not release snapshots the caller
  // has not successfully acquired yet (BeginReadInternal/BeginWriteInternal
  // handle their own failure cleanup).
  FActive := False;
  FDirty := TDictionary<Int64, TSuzunePageImage>.Create();

  Kind := ADatabase.ReadPageAt(SuzuneMetaPageNo, ASnapshot, Buf);
  if Kind <> pkMeta then
    raise ESuzuneCorruptError.Create('Database page 0 is not a meta page');
  FMeta := ReadMetaPage(Buf);
  FActive := True;
end;

destructor TSuzuneTransaction.Destroy();
begin
  try
    if FActive then
      Rollback();
  except
  end;
  inherited Destroy();
end;

procedure TSuzuneTransaction.CheckActive();
begin
  if not FActive then
    raise ESuzuneStateError.Create('Transaction is not active');
end;

procedure TSuzuneTransaction.SetDirty(APageNo: TPageNo;
  const APage: TPageBuffer);
var
  Key: Int64;
  Img: TSuzunePageImage;
begin
  Key := Int64(APageNo);
  if not FDirty.TryGetValue(Key, Img) then
  begin
    Img := TSuzunePageImage.Create();
    FDirty.Add(Key, Img);
  end;
  Img.Data := APage;
end;

procedure TSuzuneTransaction.WriteMeta();
var
  Buf: TPageBuffer;
begin
  MakeMetaPage(Buf, FMeta);
  SetDirty(SuzuneMetaPageNo, Buf);
end;

function TSuzuneTransaction.ReadPage(APageNo: TPageNo;
  var APage: TPageBuffer): TPageKind;
var
  Key: Int64;
  Img: TSuzunePageImage;
begin
  CheckActive();
  if APageNo >= FMeta.PageCount then
    raise ESuzunePageError.Create('Page number out of range: ' +
      IntToStr(APageNo));

  Key := Int64(APageNo);
  if FDirty.TryGetValue(Key, Img) then
  begin
    APage := Img.Data;
    Result := ValidatePage(APage, APageNo);
    Exit;
  end;

  Result := FDatabase.ReadPageAt(APageNo, FSnapshot, APage);
end;

procedure TSuzuneTransaction.WritePage(APageNo: TPageNo;
  const APage: TPageBuffer);
var
  Kind: TPageKind;
begin
  CheckActive();
  if FReadOnly then
    raise ESuzuneStateError.Create('Cannot write in a read-only transaction');
  if (APageNo = SuzuneMetaPageNo) or (APageNo >= FMeta.PageCount) then
    raise ESuzunePageError.Create('Page number out of range: ' +
      IntToStr(APageNo));

  Kind := ValidatePage(APage, APageNo);
  if Kind <> pkData then
    raise ESuzuneStateError.Create('Only data pages may be written directly');

  SetDirty(APageNo, APage);
end;

function TSuzuneTransaction.AllocatePage(): TPageNo;
var
  Buf: TPageBuffer;
  Zero: TPagePayload;
  Kind: TPageKind;
  NewPage: TPageNo;
  NextFree: TPageNo;
begin
  CheckActive();
  if FReadOnly then
    raise ESuzuneStateError.Create('Cannot allocate in a read-only transaction');

  FillByte(Zero, SizeOf(Zero), 0);

  if FMeta.FreeHead <> 0 then
  begin
    NewPage := FMeta.FreeHead;
    Kind := ReadPage(NewPage, Buf);
    if Kind <> pkFree then
      raise ESuzuneCorruptError.Create('Free list points to a non-free page ' +
        IntToStr(NewPage));

    NextFree := ReadUInt32LE(Buf, SuzunePageHeaderSize + FreeNextOffset);
    if (NextFree <> 0) and
       ((NextFree = SuzuneMetaPageNo) or (NextFree >= FMeta.PageCount)) then
      raise ESuzuneCorruptError.Create('Free list chain is corrupt');

    if FMeta.FreeCount = 0 then
      raise ESuzuneCorruptError.Create('Free list count is inconsistent');

    FMeta.FreeHead := NextFree;
    Dec(FMeta.FreeCount);
    Inc(FMeta.ChangeCounter);
    WriteMeta();

    MakeDataPage(Buf, NewPage, Zero);
    SetDirty(NewPage, Buf);
    Result := NewPage;
    Exit;
  end;

  if FMeta.PageCount = $FFFFFFFF then
    raise ESuzuneError.Create('Database has reached the page limit');

  NewPage := FMeta.PageCount;
  Inc(FMeta.PageCount);
  Inc(FMeta.ChangeCounter);
  WriteMeta();

  MakeDataPage(Buf, NewPage, Zero);
  SetDirty(NewPage, Buf);
  Result := NewPage;
end;

procedure TSuzuneTransaction.FreePage(APageNo: TPageNo);
var
  Buf: TPageBuffer;
  Kind: TPageKind;
begin
  CheckActive();
  if FReadOnly then
    raise ESuzuneStateError.Create('Cannot free pages in a read-only transaction');
  if (APageNo = SuzuneMetaPageNo) or (APageNo >= FMeta.PageCount) then
    raise ESuzunePageError.Create('Page number out of range: ' +
      IntToStr(APageNo));

  Kind := ReadPage(APageNo, Buf);
  if Kind = pkFree then
    raise ESuzunePageError.Create('Page is already free: ' + IntToStr(APageNo));
  if Kind = pkMeta then
    raise ESuzunePageError.Create('The meta page cannot be freed');

  MakeFreePage(Buf, APageNo, FMeta.FreeHead);
  SetDirty(APageNo, Buf);

  FMeta.FreeHead := APageNo;
  Inc(FMeta.FreeCount);
  Inc(FMeta.ChangeCounter);
  WriteMeta();
end;

function TSuzuneTransaction.MetaInfo(): TMetaPage;
begin
  CheckActive();
  Result := FMeta;
end;

procedure TSuzuneTransaction.Commit();
begin
  CheckActive();

  if FReadOnly then
  begin
    FActive := False;
    FDatabase.EndTransaction(FConnection, False);
    Exit;
  end;

  try
    if FDirty.Count > 0 then
    begin
      FDatabase.CommitDirty(FDirty, FMeta.PageCount);
      FDirty.Clear();
    end;
    FActive := False;
  except
    FActive := False;
    FDatabase.EndTransaction(FConnection, True);
    raise;
  end;

  FDatabase.EndTransaction(FConnection, True);
  FDatabase.MaybeAutoCheckpoint();
end;

procedure TSuzuneTransaction.Rollback();
begin
  if not FActive then Exit;
  FActive := False;
  FDirty.Clear();
  FDatabase.EndTransaction(FConnection, not FReadOnly);
end;

{ ---- TSuzuneConnection ---------------------------------------------------- }

constructor TSuzuneConnection.Create(ADatabase: TSuzuneDatabase;
  const AOptions: TSuzuneConnectionOptions);
begin
  inherited Create();
  FOptions := AOptions;
  FActiveTransactions := 0;
  FClosed := False;
  if ADatabase = nil then
    raise ESuzuneStateError.Create('Connection requires a database');
  ADatabase.FLock.Enter();
  try
    if ADatabase.FClosed then
      raise ESuzuneStateError.Create('Database is closed');
    if ADatabase.FClosing then
      raise ESuzuneStateError.Create('Database is closing');
    if ADatabase.FReadOnly and not AOptions.ReadOnly then
      raise ESuzuneStateError.Create(
        'Database environment is read-only; open a read-only connection');
    Inc(ADatabase.FConnections);
  finally
    ADatabase.FLock.Leave();
  end;
  // Assign only after the handle is registered, so a failed constructor's
  // destructor cannot decrement the connection count.
  FDatabase := ADatabase;
end;

constructor TSuzuneConnection.Create(ADatabase: TSuzuneDatabase);
begin
  Create(ADatabase, DefaultConnectionOptions());
end;

destructor TSuzuneConnection.Destroy();
begin
  try
    Close();
  except
  end;
  inherited Destroy();
end;

function TSuzuneConnection.GetActiveTransactions(): Int;
var
  Db: TSuzuneDatabase;
begin
  Db := FDatabase;
  if Db = nil then
  begin
    Result := 0;
    Exit;
  end;
  Db.FLock.Enter();
  try
    Result := FActiveTransactions;
  finally
    Db.FLock.Leave();
  end;
end;

function TSuzuneConnection.GetClosed(): Boolean;
var
  Db: TSuzuneDatabase;
begin
  Db := FDatabase;
  if Db = nil then
  begin
    Result := True;
    Exit;
  end;
  Db.FLock.Enter();
  try
    Result := FClosed;
  finally
    Db.FLock.Leave();
  end;
end;

function TSuzuneConnection.GetDatabase(): TSuzuneDatabase;
begin
  Result := FDatabase;
end;

function TSuzuneConnection.GetReadOnly(): Boolean;
begin
  Result := FOptions.ReadOnly;
end;

function TSuzuneConnection.GetBusyTimeoutMs(): Int;
begin
  Result := FOptions.BusyTimeoutMs;
end;

function TSuzuneConnection.BeginRead(): TSuzuneTransaction;
var
  Db: TSuzuneDatabase;
begin
  Db := GetDatabase();
  if Db = nil then
    raise ESuzuneStateError.Create('Connection is closed');
  Result := Db.BeginReadInternal(Self);
end;

function TSuzuneConnection.BeginWrite(): TSuzuneTransaction;
var
  Db: TSuzuneDatabase;
begin
  if FOptions.ReadOnly then
    raise ESuzuneStateError.Create(
      'Cannot start a write transaction on a read-only connection');
  Db := GetDatabase();
  if Db = nil then
    raise ESuzuneStateError.Create('Connection is closed');
  Result := Db.BeginWriteInternal(Self, FOptions.BusyTimeoutMs);
end;

function TSuzuneConnection.Checkpoint(): Boolean;
var
  Db: TSuzuneDatabase;
begin
  if FOptions.ReadOnly then
    raise ESuzuneStateError.Create(
      'Cannot checkpoint through a read-only connection');
  if Closed then
    raise ESuzuneStateError.Create('Connection is closed');
  Db := GetDatabase();
  if Db = nil then
    raise ESuzuneStateError.Create('Connection is closed');
  Result := Db.Checkpoint();
end;

procedure TSuzuneConnection.Close();
var
  Db: TSuzuneDatabase;
begin
  Db := FDatabase;
  if Db = nil then Exit;
  Db.FLock.Enter();
  try
    if FClosed then Exit;
    if FActiveTransactions > 0 then
      raise ESuzuneStateError.Create(
        'Cannot close a connection while its transactions are active');
    FClosed := True;
    // Keep FDatabase intact (it is immutable after construction) so a
    // concurrent reader never races an ARC assignment here. Closed state is
    // carried by FClosed and checked under the database lock.
    if Db.FConnections > 0 then
      Dec(Db.FConnections);
  finally
    Db.FLock.Leave();
  end;
end;

{ ---- TSuzuneCheckpointThread --------------------------------------------- }

constructor TSuzuneCheckpointThread.Create(ADatabase: TSuzuneDatabase;
  AIntervalMs: Int);
begin
  inherited Create(True);
  FDatabase := ADatabase;
  FIntervalMs := AIntervalMs;
  if FIntervalMs <= 0 then
    FIntervalMs := 1000;
  FStop := TEvent.Create(True, False);
end;

procedure TSuzuneCheckpointThread.Execute();
var
  Db: TSuzuneDatabase;
  Timeout: UInt32;
begin
  Timeout := UInt32(FIntervalMs);
  while not Terminated do
  begin
    if FStop.WaitFor(Timeout) = wrSignaled then
      Exit;
    if Terminated then
      Exit;
    Db := FDatabase;
    if Db = nil then
      Exit;
    try
      Db.RunBackgroundCheckpoint();
    except
    end;
  end;
end;

procedure TSuzuneCheckpointThread.Stop();
begin
  FStop.SetEvent();
  Terminate();
  WaitFor();
end;

{ ---- TSuzuneDatabase ------------------------------------------------------ }

constructor TSuzuneDatabase.Init(const APath: string;
  const AOptions: TSuzuneDatabaseOptions);
var
  Buf: TPageBuffer;
  Meta: TMetaPage;
  Kind: TPageKind;
  Id: UInt64;
  Zero: TPagePayload;
  FileSize: Int64;
begin
  inherited Create();
  FPath := APath;
  FClosed := False;
  FClosing := False;
  FActiveSnapshots := 0;
  FConnections := 0;
  FRefCount := 0;
  FBackgroundJobs := 0;
  FCheckpointCount := 0;
  FCheckpointThread := nil;
  FCache := nil;
  FReadOnly := AOptions.ReadOnly;
  FOptions := AOptions;
  FAutoCheckpointBytes := AOptions.AutoCheckpointBytes;
  FWalSizeLimitBytes := AOptions.WalSizeLimitBytes;
  FCheckpointIntervalMs := AOptions.CheckpointIntervalMs;
  FWriterLock := TCriticalSection.Create();
  FLock := TCriticalSection.Create();
  FWaitEvent := TEvent.Create(True, False);
  FCloseEvent := TEvent.Create(True, False);
  FillRandomBytes(@FSessionId, SizeOf(FSessionId));
  if FSessionId = 0 then
    FSessionId := 1;

  if FReadOnly and not FileExists(APath) then
    raise ESuzuneStateError.Create('Database file does not exist: ' + APath);
  if (not FReadOnly) and (not AOptions.CreateIfMissing) and
     (not FileExists(APath)) then
    raise ESuzuneStateError.Create('Database file does not exist: ' + APath);

  FPager := TSuzunePager.Create(APath,
    AOptions.CreateIfMissing and (not FReadOnly), FReadOnly);
  try
    if not WaitForFileLock(not FReadOnly, AOptions.BusyTimeoutMs) then
      raise ESuzuneBusyError.Create(
        'Database is locked by another process: ' + APath);

    FileSize := FPager.FileSizeBytes();
    if FileSize = 0 then
    begin
      if FReadOnly or (not AOptions.CreateIfMissing) then
        raise ESuzuneCorruptError.Create('Database file is empty: ' + APath);
      FillRandomBytes(@Id, SizeOf(Id));
      if Id = 0 then
        Id := 1;

      Meta.PageCount := 2;   // page 0 meta, page 1 catalog
      Meta.FreeHead := 0;
      Meta.FreeCount := 0;
      Meta.ChangeCounter := 1;
      Meta.DatabaseId := Id;
      MakeMetaPage(Buf, Meta);
      FPager.WritePage(0, Buf);

      FillByte(Zero, SizeOf(Zero), 0);
      MakeDataPage(Buf, 1, Zero);
      FPager.WritePage(1, Buf);

      FPager.Sync();
      FDatabaseId := Id;
    end
    else
    begin
      if (FileSize < Int64(2) * SuzunePageSize) or
         ((FileSize mod SuzunePageSize) <> 0) then
        raise ESuzuneCorruptError.Create(
          'Database file has an invalid size: ' + IntToStr(FileSize));
      Kind := FPager.ReadPage(0, Buf);
      if Kind <> pkMeta then
        raise ESuzuneCorruptError.Create('Database page 0 is not a meta page');
      Meta := ReadMetaPage(Buf);
      FDatabaseId := Meta.DatabaseId;
      if Meta.PageCount < 2 then
        raise ESuzuneCorruptError.Create('Database is missing its catalog page');
      if FPager.FilePageCount() < Meta.PageCount then
        raise ESuzuneCorruptError.Create('Database file is truncated');
    end;

    FWal := TSuzuneWal.Create(APath + '-wal', FDatabaseId, FReadOnly);

    if AOptions.CacheBytes > 0 then
      FCache := TSuzunePageCache.Create(CachePageBudget(AOptions.CacheBytes));

    if (not FReadOnly) and (FCheckpointIntervalMs > 0) then
      StartCheckpointThreadOnly(FCheckpointIntervalMs);
  except
    if FCheckpointThread <> nil then
      StopCheckpointThreadOnly();
    try
      if FWal <> nil then
        FWal.Close();
    except
    end;
    try
      if FPager <> nil then
        FPager.Close();
    except
    end;
    FWal := nil;
    FPager := nil;
    FCache := nil;
    FClosed := True;
    raise;
  end;
end;

destructor TSuzuneDatabase.Destroy();
begin
  try
    if not FClosed then
    begin
      StopCheckpointThreadOnly();
      CloseResources();
      FClosed := True;
    end;
  except
  end;
  inherited Destroy();
end;

procedure TSuzuneDatabase.EnterWriter(ATimeoutMs: Int);
var
  Deadline: Int64;
begin
  if FWriterLock.TryEnter() then
    Exit;
  if ATimeoutMs = 0 then
    raise ESuzuneBusyError.Create('Database writer is busy');
  if ATimeoutMs < 0 then
  begin
    FWriterLock.Enter();
    Exit;
  end;
  Deadline := MonoMillis() + ATimeoutMs;
  while True do
  begin
    FWaitEvent.WaitFor(1);
    if FWriterLock.TryEnter() then
      Exit;
    if MonoMillis() >= Deadline then
      raise ESuzuneBusyError.Create(
        'Timed out waiting for the database writer lock');
  end;
end;

procedure TSuzuneDatabase.LeaveWriter();
begin
  FWriterLock.Leave();
end;

function TSuzuneDatabase.WaitForFileLock(AExclusive: Boolean;
  ATimeoutMs: Int): Boolean;
var
  Deadline: Int64;
begin
  if FPager.TryLock(AExclusive) then
    Exit(True);
  if ATimeoutMs = 0 then
    Exit(False);
  if ATimeoutMs > 0 then
    Deadline := MonoMillis() + ATimeoutMs
  else
    Deadline := 0;
  while True do
  begin
    FWaitEvent.WaitFor(1);
    if FPager.TryLock(AExclusive) then
      Exit(True);
    if (ATimeoutMs > 0) and (MonoMillis() >= Deadline) then
      Exit(False);
  end;
end;

function TSuzuneDatabase.CheckpointLocked(): Boolean;
var
  I: Int;
  PageNo: TPageNo;
  Buf: TPageBuffer;
  Latest: TPageNo;
begin
  FLock.Enter();
  try
    if FClosed then
    begin
      Result := False;
      Exit;
    end;
    if FReadOnly then
    begin
      Result := False;
      Exit;
    end;
    if FActiveSnapshots > 0 then
    begin
      Result := False;
      Exit;
    end;
    if FWal.FrameCount() = 0 then
    begin
      Result := True;
      Exit;
    end;

    // No transaction is active, so no reader can be using cached pages. Clear
    // before touching the main file so a partial/failed checkpoint also
    // leaves no stale main-page or soon-to-be-reused WAL-frame entries.
    if FCache <> nil then
      FCache.Clear();

    Latest := FWal.LatestDbSize();

    // Write data pages first, then the meta page, so a crash can never
    // leave the main file claiming pages that have not been written.
    // Extend the main file before writing the new meta page: if the
    // process dies in between, the file is merely padded with zeros that
    // the old meta page does not reference, instead of claiming a page
    // count the file has not reached.
    FPager.SetFilePageCount(Latest);

    for I := 0 to FWal.CommittedPageCount() - 1 do
    begin
      PageNo := FWal.CommittedPageNo(I);
      if PageNo <> SuzuneMetaPageNo then
      begin
        FWal.ReadLatestPage(PageNo, Buf);
        FPager.WritePage(PageNo, Buf);
      end;
    end;

    if FWal.ReadLatestPage(SuzuneMetaPageNo, Buf) then
      FPager.WritePage(SuzuneMetaPageNo, Buf);
    FPager.Sync();

    FWal.Reset();
    Inc(FCheckpointCount);
    Result := True;
  finally
    FLock.Leave();
  end;
end;

procedure TSuzuneDatabase.CloseResources();
begin
  if FWal <> nil then
  begin
    try
      FWal.Close();
    except
    end;
    FWal := nil;
  end;
  if FPager <> nil then
  begin
    try
      FPager.Close();
    except
    end;
    FPager := nil;
  end;
  FCache := nil;
end;

procedure TSuzuneDatabase.ShutdownForFinalization();
begin
  StopCheckpointThreadOnly();
  try
    CloseResources();
  except
  end;
  FClosed := True;
  FClosing := False;
end;

procedure TSuzuneDatabase.StartCheckpointThreadOnly(AIntervalMs: Int);
begin
  if FReadOnly or FClosed then Exit;
  if FCheckpointThread <> nil then
    StopCheckpointThreadOnly();
  FCheckpointIntervalMs := AIntervalMs;
  if FCheckpointIntervalMs <= 0 then Exit;
  FCheckpointThread := TSuzuneCheckpointThread.Create(Self,
    FCheckpointIntervalMs);
  FCheckpointThread.Start();
end;

procedure TSuzuneDatabase.StopCheckpointThreadOnly();
var
  T: TSuzuneCheckpointThread;
begin
  if FCheckpointThread = nil then Exit;
  T := FCheckpointThread;
  FCheckpointThread := nil;
  try
    T.Stop();
  except
  end;
end;

procedure TSuzuneDatabase.RunBackgroundCheckpoint();
var
  Bytes, AutoBytes, LimitBytes: Int64;
begin
  if FReadOnly then Exit;
  FLock.Enter();
  try
    if FClosed or FClosing or (FWal = nil) then Exit;
    AutoBytes := FAutoCheckpointBytes;
    LimitBytes := FWalSizeLimitBytes;
    Bytes := FWal.Bytes();
  finally
    FLock.Leave();
  end;
  if (AutoBytes <= 0) and (LimitBytes <= 0) then
  begin
    // Plain periodic background checkpointing when no threshold is set.
    if Bytes <= WalHeaderSize then Exit;
  end
  else
  begin
    if (AutoBytes > 0) and (Bytes >= AutoBytes) then
    else if (LimitBytes > 0) and (Bytes >= LimitBytes) then
    else
      Exit;
  end;
  try
    TryCheckpoint();
  except
  end;
end;

procedure TSuzuneDatabase.MaybeAutoCheckpoint();
var
  Bytes, AutoBytes, LimitBytes: Int64;
begin
  if FReadOnly then Exit;
  FLock.Enter();
  try
    if FClosed or FClosing or (FWal = nil) then Exit;
    AutoBytes := FAutoCheckpointBytes;
    LimitBytes := FWalSizeLimitBytes;
    Bytes := FWal.Bytes();
  finally
    FLock.Leave();
  end;
  if (AutoBytes <= 0) and (LimitBytes <= 0) then Exit;
  if ((AutoBytes > 0) and (Bytes >= AutoBytes)) or
     ((LimitBytes > 0) and (Bytes >= LimitBytes)) then
  begin
    try
      TryCheckpoint();
    except
    end;
  end;
end;

function TSuzuneDatabase.EnsureWalUnderLimit(): Boolean;
var
  Bytes, LimitBytes: Int64;
  Frames: Int;
begin
  FLock.Enter();
  try
    if FClosed or (FWal = nil) then
      raise ESuzuneStateError.Create('Database is closed');
    LimitBytes := FWalSizeLimitBytes;
    Bytes := FWal.Bytes();
    Frames := FWal.FrameCount();
  finally
    FLock.Leave();
  end;
  if LimitBytes <= 0 then
  begin
    Result := True;
    Exit;
  end;
  // An empty WAL has only its 48-byte header. A limit below that size is
  // always satisfied while there is nothing to checkpoint.
  if (Frames = 0) or (Bytes < LimitBytes) then
  begin
    Result := True;
    Exit;
  end;
  // We hold the writer lock here, so no other writer can append. A
  // checkpoint is possible only when no snapshots are active.
  Result := CheckpointLocked();
end;

function TSuzuneDatabase.ReadPageAt(APageNo: TPageNo; ASnapshot: Int;
  var APage: TPageBuffer): TPageKind;
var
  Found: Boolean;
  FrameIndex: Int;
  CacheKey: Int64;
  CachedKind: TPageKind;
begin
  FLock.Enter();
  try
    Found := FWal.TryFindFrame(APageNo, ASnapshot, FrameIndex);
  finally
    FLock.Leave();
  end;

  // The caller is an active transaction, so its snapshot prevents Close and
  // checkpoint from releasing or rewriting the cached pages until it ends.
  if Found then
  begin
    CacheKey := WalCacheKey(FrameIndex);
    if (FCache <> nil) and
       FCache.Lookup(CacheKey, APage, CachedKind) then
    begin
      Result := CachedKind;
      Exit;
    end;
    FWal.ReadFrame(FrameIndex, APage);
    Result := ValidatePage(APage, APageNo);
    if FCache <> nil then
      FCache.Store(CacheKey, APage, Result);
  end
  else
  begin
    CacheKey := MainCacheKey(APageNo);
    if (FCache <> nil) and
       FCache.Lookup(CacheKey, APage, CachedKind) then
    begin
      Result := CachedKind;
      Exit;
    end;
    Result := FPager.ReadPage(APageNo, APage);
    if FCache <> nil then
      FCache.Store(CacheKey, APage, Result);
  end;
end;

function TSuzuneDatabase.BeginReadInternal(AConnection: TSuzuneConnection):
  TSuzuneTransaction;
var
  Snap: Int;
begin
  FLock.Enter();
  try
    if FClosed then
      raise ESuzuneStateError.Create('Database is closed');
    if FClosing then
      raise ESuzuneStateError.Create('Database is closing');
    if (AConnection <> nil) and AConnection.FClosed then
      raise ESuzuneStateError.Create('Connection is closed');
    Inc(FActiveSnapshots);
    if AConnection <> nil then
      Inc(AConnection.FActiveTransactions);
    Snap := FWal.FrameCount();
  finally
    FLock.Leave();
  end;

  try
    Result := TSuzuneTransaction.Create(Self, AConnection, Snap, True);
  except
    FLock.Enter();
    try
      Dec(FActiveSnapshots);
      if AConnection <> nil then
        Dec(AConnection.FActiveTransactions);
    finally
      FLock.Leave();
    end;
    raise;
  end;
end;

function TSuzuneDatabase.BeginWriteInternal(AConnection: TSuzuneConnection;
  ATimeoutMs: Int): TSuzuneTransaction;
var
  Snap: Int;
  Ok: Boolean;
begin
  if FClosed then
    raise ESuzuneStateError.Create('Database is closed');
  if FReadOnly then
    raise ESuzuneStateError.Create(
      'Cannot start a write transaction on a read-only database');
  if (AConnection <> nil) and AConnection.FOptions.ReadOnly then
    raise ESuzuneStateError.Create(
      'Cannot start a write transaction on a read-only connection');

  EnterWriter(ATimeoutMs);
  try
    // Re-check under the locks: a concurrent Close could have completed after
    // the initial check and before EnterWriter succeeded.
    FLock.Enter();
    try
      if FClosed then
        raise ESuzuneStateError.Create('Database is closed');
      if FClosing then
        raise ESuzuneStateError.Create('Database is closing');
      if FReadOnly then
        raise ESuzuneStateError.Create(
          'Cannot start a write transaction on a read-only database');
      if (AConnection <> nil) and AConnection.FClosed then
        raise ESuzuneStateError.Create('Connection is closed');
      if (AConnection <> nil) and AConnection.FOptions.ReadOnly then
        raise ESuzuneStateError.Create(
          'Cannot start a write transaction on a read-only connection');
    finally
      FLock.Leave();
    end;

    Ok := EnsureWalUnderLimit();
    if not Ok then
      raise ESuzuneBusyError.Create(
        'WAL size limit reached and active transactions prevent a checkpoint');

    FLock.Enter();
    try
      if FClosed then
        raise ESuzuneStateError.Create('Database is closed');
      if FClosing then
        raise ESuzuneStateError.Create('Database is closing');
      if (AConnection <> nil) and AConnection.FClosed then
        raise ESuzuneStateError.Create('Connection is closed');
      Inc(FActiveSnapshots);
      if AConnection <> nil then
        Inc(AConnection.FActiveTransactions);
      Snap := FWal.FrameCount();
    finally
      FLock.Leave();
    end;

    try
      Result := TSuzuneTransaction.Create(Self, AConnection, Snap, False);
    except
      FLock.Enter();
      try
        Dec(FActiveSnapshots);
        if AConnection <> nil then
          Dec(AConnection.FActiveTransactions);
      finally
        FLock.Leave();
      end;
      raise;
    end;
  except
    LeaveWriter();
    raise;
  end;
end;

procedure TSuzuneDatabase.EndTransaction(AConnection: TSuzuneConnection;
  AWasWrite: Boolean);
begin
  FLock.Enter();
  try
    if FActiveSnapshots > 0 then
      Dec(FActiveSnapshots);
    if AConnection <> nil then
      if AConnection.FActiveTransactions > 0 then
        Dec(AConnection.FActiveTransactions);
  finally
    FLock.Leave();
  end;
  if AWasWrite then
    LeaveWriter();
end;

procedure TSuzuneDatabase.CommitDirty(
  ADirty: TDictionary<Int64, TSuzunePageImage>; ANewPageCount: TPageNo);
var
  Keys: TList<Int64>;
  Img: TSuzunePageImage;
  I: Int;
begin
  Keys := ADirty.Keys();
  FWal.BeginAppend();
  try
    for I := 0 to Keys.Count - 1 do
    begin
      Img := ADirty[Keys[I]];
      FWal.AppendPage(TPageNo(Keys[I]), Img.Data);
    end;
    FWal.WriteCommit(ANewPageCount);

    FLock.Enter();
    try
      FWal.PublishCommit();
    finally
      FLock.Leave();
    end;
  except
    FWal.RollbackAppend();
    raise;
  end;
end;

{ ---- public factory / lifecycle ------------------------------------------ }

static function TSuzuneDatabase.Create(const APath: string;
  ACreateIfMissing: Boolean = True): TSuzuneDatabase;
var
  Options: TSuzuneDatabaseOptions;
begin
  Options := DefaultDatabaseOptions();
  Options.CreateIfMissing := ACreateIfMissing;
  Result := TSuzuneDatabase.CreateWithOptions(APath, Options);
end;

static function TSuzuneDatabase.CreateWithOptions(const APath: string;
  const AOptions: TSuzuneDatabaseOptions): TSuzuneDatabase;
var
  Key: string;
  Existing: TSuzuneDatabase;
  NewDb: TSuzuneDatabase;
  WaitForOpen: TEvent;
  OpenEvent: TEvent;
begin
  if Trim(APath) = '' then
    raise ESuzuneError.Create('Database path must not be empty');
  Key := CanonicalPath(APath);

  // EnvLock guards only the registry. It is never held across Init or a
  // blocking lock wait, so an open waiting on another process does not stall
  // unrelated environments, and Close does not need it while waiting for a
  // writer.
  while True do
  begin
    OpenEvent := nil;
    EnvLock.Enter();
    try
      if Envs.TryGetValue(Key, Existing) then
      begin
        if Existing.FClosed then
        begin
          Envs.Remove(Key);
          Existing := nil;
        end;
      end;

      if Existing <> nil then
      begin
        if Existing.FClosing then
          WaitForOpen := Existing.FCloseEvent
        else
        begin
          if Existing.FReadOnly <> AOptions.ReadOnly then
          begin
            if AOptions.ReadOnly then
              raise ESuzuneStateError.Create(
                'Database is already open read-write; use OpenConnection ' +
                'with ReadOnly to get a read-only handle')
            else
              raise ESuzuneStateError.Create(
                'Database is already open read-only');
          end;
          Inc(Existing.FRefCount);
          Result := Existing;
          Exit;
        end;
      end
      else if Opening.TryGetValue(Key, OpenEvent) then
        WaitForOpen := OpenEvent
      else
      begin
        // Claim the opening slot. The event is owned by the registry until
        // this open finishes, so waiters can block on it.
        OpenEvent := TEvent.Create(True, False);
        Opening.Add(Key, OpenEvent);
      end;
    finally
      EnvLock.Leave();
    end;

    if WaitForOpen <> nil then
    begin
      WaitForOpen.WaitFor(INFINITE);
      Continue;
    end;

    // This thread owns the opening slot and must always release it and wake
    // waiters, whether Init succeeds or raises. Publish the environment and
    // remove the opening entry under one EnvLock hold so a waiter that wakes
    // finds either the new environment or (after a failed open) a free slot.
    try
      NewDb := TSuzuneDatabase.Init(Key, AOptions);
      EnvLock.Enter();
      try
        NewDb.FRefCount := 1;
        Envs.Add(Key, NewDb);
        Opening.Remove(Key);
        Result := NewDb;
      finally
        EnvLock.Leave();
      end;
      // OpenEvent may be the event a waiter is parked on; release our local
      // reference after waking it so the last release cannot free it while
      // SetEvent is running.
      OpenEvent.SetEvent();
      OpenEvent := nil;
      Exit;
    except
      EnvLock.Enter();
      try
        Opening.Remove(Key);
      finally
        EnvLock.Leave();
      end;
      OpenEvent.SetEvent();
      OpenEvent := nil;
      raise;
    end;
  end;
end;

procedure TSuzuneDatabase.Close();
var
  WasBackground: Boolean;
  CloseEvent: TEvent;
  BackgroundInterval: Int;
begin
  if FClosed then Exit;
  WasBackground := False;
  CloseEvent := nil;
  EnvLock.Enter();
  try
    if FClosed then Exit;
    if FRefCount > 1 then
    begin
      Dec(FRefCount);
      Exit;
    end;
    if FClosing then
      raise ESuzuneStateError.Create('Database is closing');
    // Set FClosing under both locks: EnvLock serialises the registry, FLock
    // synchronises with transaction starts that check FClosing. No new
    // transaction or connection can start once FClosing is visible, so Close
    // does not need the writer lock and cannot deadlock with a writer thread
    // that opens or closes another environment.
    FLock.Enter();
    try
      FClosing := True;
      FCloseEvent.ResetEvent();
      BackgroundInterval := FCheckpointIntervalMs;
    finally
      FLock.Leave();
    end;
  finally
    EnvLock.Leave();
  end;

  // From here on EnvLock is not held, so a close waiting for a checkpointer
  // cannot deadlock with another environment's lifecycle calls.
  try
    // Give an immediate state error rather than waiting out the busy timeout
    // when a transaction, connection or job still pins the environment.
    FLock.Enter();
    try
      if FActiveSnapshots > 0 then
        raise ESuzuneStateError.Create(
          'Cannot close the database while transactions are active');
      if FConnections > 0 then
        raise ESuzuneStateError.Create(
          'Cannot close the database while connections are open');
      if FBackgroundJobs > 0 then
        raise ESuzuneStateError.Create(
          'Cannot close the database while background jobs are running');
    finally
      FLock.Leave();
    end;

    // Stop the background checkpointer before releasing resources; an
    // in-progress checkpoint finishes, then the thread exits.
    WasBackground := FCheckpointThread <> nil;
    StopCheckpointThreadOnly();
    try
      FLock.Enter();
      try
        if FActiveSnapshots > 0 then
          raise ESuzuneStateError.Create(
            'Cannot close the database while transactions are active');
        if FConnections > 0 then
          raise ESuzuneStateError.Create(
            'Cannot close the database while connections are open');
        if FBackgroundJobs > 0 then
          raise ESuzuneStateError.Create(
            'Cannot close the database while background jobs are running');
        // Mark closed before releasing resources so any concurrent operation
        // (for example a late auto-checkpoint) observes the closed state and
        // never touches a nil WAL or pager.
        FClosed := True;
        CloseResources();
      finally
        FLock.Leave();
      end;
    except
      if WasBackground and (not FClosed) and (not FReadOnly) and
         (BackgroundInterval > 0) then
        StartCheckpointThreadOnly(BackgroundInterval);
      raise;
    end;
  except
    EnvLock.Enter();
    try
      FLock.Enter();
      try
        FClosing := False;
      finally
        FLock.Leave();
      end;
      FCloseEvent.SetEvent();
    finally
      EnvLock.Leave();
    end;
    raise;
  end;

  EnvLock.Enter();
  try
    Envs.Remove(FPath);
    FRefCount := 0;
    FLock.Enter();
    try
      FClosing := False;
    finally
      FLock.Leave();
    end;
    CloseEvent := FCloseEvent;
  finally
    EnvLock.Leave();
  end;
  CloseEvent.SetEvent();
end;

function TSuzuneDatabase.OpenConnection(): TSuzuneConnection;
begin
  Result := OpenConnection(DefaultConnectionOptions());
end;

function TSuzuneDatabase.OpenConnection(
  const AOptions: TSuzuneConnectionOptions): TSuzuneConnection;
begin
  // TSuzuneConnection.Create validates open/closing state under FLock.
  Result := TSuzuneConnection.Create(Self, AOptions);
end;

function TSuzuneDatabase.BeginRead(): TSuzuneTransaction;
begin
  Result := BeginReadInternal(nil);
end;

function TSuzuneDatabase.BeginWrite(): TSuzuneTransaction;
begin
  Result := BeginWriteInternal(nil, FOptions.BusyTimeoutMs);
end;

function TSuzuneDatabase.Checkpoint(): Boolean;
begin
  FLock.Enter();
  try
    if FClosed then
      raise ESuzuneStateError.Create('Database is closed');
    if FClosing then
      raise ESuzuneStateError.Create('Database is closing');
    if FReadOnly then
      raise ESuzuneStateError.Create('Cannot checkpoint a read-only database');
    // Any active transaction (reader or writer) pins the WAL, including a
    // write transaction on the calling thread; report False rather than
    // waiting on (or deadlocking on) the writer lock.
    if FActiveSnapshots > 0 then
    begin
      Result := False;
      Exit;
    end;
  finally
    FLock.Leave();
  end;
  if not FWriterLock.TryEnter() then
  begin
    Result := False;
    Exit;
  end;
  try
    Result := CheckpointLocked();
  finally
    FWriterLock.Leave();
  end;
end;

function TSuzuneDatabase.TryCheckpoint(): Boolean;
begin
  if FReadOnly then
  begin
    Result := False;
    Exit;
  end;
  FLock.Enter();
  try
    if FClosed or FClosing then
    begin
      Result := False;
      Exit;
    end;
  finally
    FLock.Leave();
  end;
  if not FWriterLock.TryEnter() then
  begin
    Result := False;
    Exit;
  end;
  try
    Result := CheckpointLocked();
  finally
    FWriterLock.Leave();
  end;
end;

procedure TSuzuneDatabase.RegisterBackgroundJob();
begin
  FLock.Enter();
  try
    if FClosed then
      raise ESuzuneStateError.Create('Database is closed');
    if FClosing then
      raise ESuzuneStateError.Create('Database is closing');
    Inc(FBackgroundJobs);
  finally
    FLock.Leave();
  end;
end;

procedure TSuzuneDatabase.UnregisterBackgroundJob();
begin
  FLock.Enter();
  try
    if FBackgroundJobs > 0 then
      Dec(FBackgroundJobs);
  finally
    FLock.Leave();
  end;
end;

function TSuzuneDatabase.NewRebuildToken(): Int64;
begin
  Result := 0;
  while Result = 0 do
    FillRandomBytes(@Result, SizeOf(Result));
end;

procedure TSuzuneDatabase.StartBackgroundCheckpoint(AIntervalMs: Int);
begin
  EnvLock.Enter();
  try
    if FClosed then
      raise ESuzuneStateError.Create('Database is closed');
    if FClosing then
      raise ESuzuneStateError.Create('Database is closing');
    if FReadOnly then
      raise ESuzuneStateError.Create(
        'Cannot start background checkpointing on a read-only database');
    if AIntervalMs <= 0 then
      raise ESuzuneError.Create(
        'Background checkpoint interval must be positive');
    StartCheckpointThreadOnly(AIntervalMs);
    FOptions.CheckpointIntervalMs := AIntervalMs;
  finally
    EnvLock.Leave();
  end;
end;

procedure TSuzuneDatabase.StopBackgroundCheckpoint();
begin
  EnvLock.Enter();
  try
    StopCheckpointThreadOnly();
    FCheckpointIntervalMs := 0;
    FOptions.CheckpointIntervalMs := 0;
  finally
    EnvLock.Leave();
  end;
end;

function TSuzuneDatabase.GetFrameCount(): Int;
begin
  FLock.Enter();
  try
    if FClosed or (FWal = nil) then
      Result := 0
    else
      Result := FWal.FrameCount();
  finally
    FLock.Leave();
  end;
end;

function TSuzuneDatabase.GetWalBytes(): Int64;
begin
  FLock.Enter();
  try
    if FClosed or (FWal = nil) then
      Result := 0
    else
      Result := FWal.Bytes();
  finally
    FLock.Leave();
  end;
end;

function TSuzuneDatabase.GetActiveSnapshots(): Int;
begin
  FLock.Enter();
  try
    Result := FActiveSnapshots;
  finally
    FLock.Leave();
  end;
end;

function TSuzuneDatabase.GetConnectionCount(): Int;
begin
  FLock.Enter();
  try
    Result := FConnections;
  finally
    FLock.Leave();
  end;
end;

function TSuzuneDatabase.GetActiveBackgroundJobs(): Int;
begin
  FLock.Enter();
  try
    Result := FBackgroundJobs;
  finally
    FLock.Leave();
  end;
end;

function TSuzuneDatabase.GetCheckpointCount(): Int;
begin
  FLock.Enter();
  try
    Result := FCheckpointCount;
  finally
    FLock.Leave();
  end;
end;

function TSuzuneDatabase.GetReadOnly(): Boolean;
begin
  Result := FReadOnly;
end;

function TSuzuneDatabase.GetBackgroundCheckpointRunning(): Boolean;
begin
  EnvLock.Enter();
  try
    Result := FCheckpointThread <> nil;
  finally
    EnvLock.Leave();
  end;
end;

function TSuzuneDatabase.GetCacheHits(): Int64;
begin
  FLock.Enter();
  try
    if FCache = nil then
      Result := 0
    else
      Result := FCache.Hits;
  finally
    FLock.Leave();
  end;
end;

function TSuzuneDatabase.GetCacheMisses(): Int64;
begin
  FLock.Enter();
  try
    if FCache = nil then
      Result := 0
    else
      Result := FCache.Misses;
  finally
    FLock.Leave();
  end;
end;

function TSuzuneDatabase.GetCacheEvictions(): Int64;
begin
  FLock.Enter();
  try
    if FCache = nil then
      Result := 0
    else
      Result := FCache.Evictions;
  finally
    FLock.Leave();
  end;
end;

function TSuzuneDatabase.GetCachePages(): Int;
begin
  FLock.Enter();
  try
    if FCache = nil then
      Result := 0
    else
      Result := FCache.PageCount;
  finally
    FLock.Leave();
  end;
end;

function TSuzuneDatabase.GetOptions(): TSuzuneDatabaseOptions;
begin
  EnvLock.Enter();
  try
    FLock.Enter();
    try
      Result := FOptions;
    finally
      FLock.Leave();
    end;
  finally
    EnvLock.Leave();
  end;
end;

procedure TSuzuneDatabase.SetAutoCheckpointBytes(AValue: Int64);
begin
  if AValue < 0 then
    raise ESuzuneError.Create('Auto-checkpoint threshold must not be negative');
  FLock.Enter();
  try
    FAutoCheckpointBytes := AValue;
    FOptions.AutoCheckpointBytes := AValue;
  finally
    FLock.Leave();
  end;
end;

procedure TSuzuneDatabase.SetWalSizeLimitBytes(AValue: Int64);
begin
  if AValue < 0 then
    raise ESuzuneError.Create('WAL size limit must not be negative');
  FLock.Enter();
  try
    FWalSizeLimitBytes := AValue;
    FOptions.WalSizeLimitBytes := AValue;
  finally
    FLock.Leave();
  end;
end;

procedure TSuzuneDatabase.SetCheckpointIntervalMs(AValue: Int);
begin
  if AValue < 0 then
    raise ESuzuneError.Create(
      'Checkpoint interval must not be negative');
  EnvLock.Enter();
  try
    if FClosing then
      raise ESuzuneStateError.Create('Database is closing');
    if FReadOnly and (AValue > 0) then
      raise ESuzuneStateError.Create(
        'Cannot enable background checkpointing on a read-only database');
    FCheckpointIntervalMs := AValue;
    FOptions.CheckpointIntervalMs := AValue;
    if (AValue > 0) and (not FReadOnly) and (not FClosed) then
      StartCheckpointThreadOnly(AValue)
    else if AValue = 0 then
      StopCheckpointThreadOnly();
  finally
    EnvLock.Leave();
  end;
end;

initialization
  EnvLock := TCriticalSection.Create();
  Envs := TDictionary<string, TSuzuneDatabase>.Create();
  Opening := TDictionary<string, TEvent>.Create();

finalization
  if Opening <> nil then
  begin
    Opening.Clear();
    Opening := nil;
  end;
  if Envs <> nil then
  begin
    if EnvLock <> nil then
      EnvLock.Enter();
    try
      if Envs <> nil then
      begin
        FinalizeList := Envs.Values();
        for FinalizeIndex := 0 to FinalizeList.Count - 1 do
          try
            FinalizeList[FinalizeIndex].ShutdownForFinalization();
          except
          end;
        FinalizeList := nil;
        Envs.Clear();
      end;
    finally
      if EnvLock <> nil then
        EnvLock.Leave();
    end;
    Envs := nil;
  end;
  EnvLock := nil;

end.
