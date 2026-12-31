unit Suzune.Database.Test;

// Tests for the SuzuDB WAL, transactions, snapshots and checkpointing.

interface

uses
  SysUtils, Classes, IO.Channels, blaise.testing,
  Suzune.Types, Suzune.Errors, Suzune.Page, Suzune.Database;

type
  TSuzuneWriterThread = class(TThread)
  private
    FDb: TSuzuneDatabase;
    FPageNo: TPageNo;
    FIterations: Int;
  public
    Failed: Boolean;
    ErrorMessage: string;
    constructor Create(ADb: TSuzuneDatabase; APageNo: TPageNo;
      AIterations: Int);
  protected
    procedure Execute(); override;
  end;

  TSuzuneReaderThread = class(TThread)
  private
    FDb: TSuzuneDatabase;
    FPageNo: TPageNo;
    FIterations: Int;
  public
    Failed: Boolean;
    ErrorMessage: string;
    constructor Create(ADb: TSuzuneDatabase; APageNo: TPageNo;
      AIterations: Int);
  protected
    procedure Execute(); override;
  end;

  TSuzuneDatabaseTest = class(TTestCase)
  private
    FPath: string;
    FWalPath: string;
    procedure DeleteDatabaseFiles();
  protected
    procedure SetUp(); override;
    procedure TearDown(); override;
  published
    procedure TestCommitAndReopen();
    procedure TestRollbackDiscardsChanges();
    procedure TestSnapshotIsolationAndUncommittedInvisibility();
    procedure TestFreeListPersistsAndReuses();
    procedure TestCheckpoint();
    procedure TestRecoveryDiscardsTornCommit();
    procedure TestLargeBufferedCommitAndRollback();
    procedure TestConcurrentReadersAndWriter();
  end;

implementation

{ ---- worker threads ------------------------------------------------------- }

constructor TSuzuneWriterThread.Create(ADb: TSuzuneDatabase; APageNo: TPageNo;
  AIterations: Int);
begin
  inherited Create(True);
  FDb := ADb;
  FPageNo := APageNo;
  FIterations := AIterations;
  Failed := False;
  ErrorMessage := '';
end;

procedure TSuzuneWriterThread.Execute();
var
  I: Int;
  Tx: TSuzuneTransaction;
  Buf: TPageBuffer;
  Payload: TPagePayload;
begin
  try
    for I := 1 to FIterations do
    begin
      FillByte(Payload, SizeOf(Payload), Byte((I mod 250) + 1));
      MakeDataPage(Buf, FPageNo, Payload);
      Tx := FDb.BeginWrite();
      try
        Tx.WritePage(FPageNo, Buf);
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

constructor TSuzuneReaderThread.Create(ADb: TSuzuneDatabase; APageNo: TPageNo;
  AIterations: Int);
begin
  inherited Create(True);
  FDb := ADb;
  FPageNo := APageNo;
  FIterations := AIterations;
  Failed := False;
  ErrorMessage := '';
end;

procedure TSuzuneReaderThread.Execute();
var
  I: Int;
  Tx: TSuzuneTransaction;
  Buf: TPageBuffer;
  Payload: TPagePayload;
begin
  try
    for I := 1 to FIterations do
    begin
      Tx := FDb.BeginRead();
      try
        Tx.ReadPage(FPageNo, Buf);
        ExtractPayload(Buf, Payload);
        if Payload[0] = 0 then
          raise ESuzuneCorruptError.Create('Read an unexpected empty page');
        Tx.Rollback();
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

procedure TSuzuneDatabaseTest.SetUp();
begin
  FPath := GetCurrentDir() + DirectorySeparator + 'suzune_db_test_' +
    IntToStr(GetProcessID()) + '.db';
  FWalPath := FPath + '-wal';
  DeleteDatabaseFiles();
end;

procedure TSuzuneDatabaseTest.TearDown();
begin
  DeleteDatabaseFiles();
end;

procedure TSuzuneDatabaseTest.DeleteDatabaseFiles();
begin
  if FileExists(FPath) then
    DeleteFile(FPath);
  if FileExists(FWalPath) then
    DeleteFile(FWalPath);
end;

procedure WritePageValue(ADb: TSuzuneDatabase; APageNo: TPageNo; AValue: Byte);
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

function ReadPageValue(ADb: TSuzuneDatabase; APageNo: TPageNo): Byte;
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

procedure WritePageValueInTransaction(ATx: TSuzuneTransaction;
  APageNo: TPageNo; AValue: Byte);
var
  Buf: TPageBuffer;
  Payload: TPagePayload;
begin
  FillByte(Payload, SizeOf(Payload), AValue);
  MakeDataPage(Buf, APageNo, Payload);
  ATx.WritePage(APageNo, Buf);
end;

function ReadPageByte(ATx: TSuzuneTransaction; APageNo: TPageNo): Byte;
var
  Buf: TPageBuffer;
  Payload: TPagePayload;
begin
  ATx.ReadPage(APageNo, Buf);
  ExtractPayload(Buf, Payload);
  Result := Payload[0];
end;

procedure TSuzuneDatabaseTest.TestCommitAndReopen();
var
  Db: TSuzuneDatabase;
  Tx: TSuzuneTransaction;
  Buf: TPageBuffer;
  Payload, ReadPayload: TPagePayload;
  PageNo: TPageNo;
  Meta: TMetaPage;
  Kind: TPageKind;
  I: Int;
  Same: Boolean;
begin
  for I := 0 to High(Payload) do
    Payload[I] := Byte((I * 5 + 7) and $FF);

  Db := TSuzuneDatabase.Create(FPath);
  try
    Tx := Db.BeginWrite();
    try
      PageNo := Tx.AllocatePage();
      AssertEquals('first allocated page', Int32(2), Int32(PageNo));
      Meta := Tx.MetaInfo();
      AssertEquals('page count after allocation', Int32(3),
        Int32(Meta.PageCount));

      MakeDataPage(Buf, PageNo, Payload);
      Tx.WritePage(PageNo, Buf);
      Tx.Commit();
    finally
      Tx.Rollback();
    end;

    AssertTrue('commit wrote WAL frames', Db.FrameCount > 0);

    Tx := Db.BeginRead();
    try
      Kind := Tx.ReadPage(PageNo, Buf);
      AssertEquals('data page kind', Int32(Ord(pkData)), Int32(Ord(Kind)));
      ExtractPayload(Buf, ReadPayload);
      Same := True;
      for I := 0 to High(Payload) do
        if ReadPayload[I] <> Payload[I] then
          Same := False;
      AssertTrue('committed payload is readable', Same);
      Tx.Commit();
    finally
      Tx.Rollback();
    end;
  finally
    Db.Close();
  end;

  // Reopen: the committed page must be recovered from the WAL.
  Db := TSuzuneDatabase.Create(FPath);
  try
    Tx := Db.BeginRead();
    try
      Meta := Tx.MetaInfo();
      AssertEquals('recovered page count', Int32(3), Int32(Meta.PageCount));
      Kind := Tx.ReadPage(PageNo, Buf);
      AssertEquals('recovered page kind', Int32(Ord(pkData)),
        Int32(Ord(Kind)));
      ExtractPayload(Buf, ReadPayload);
      AssertEquals('recovered payload byte', Int32(Payload[0]),
        Int32(ReadPayload[0]));
      AssertEquals('recovered last payload byte', Int32(Payload[100]),
        Int32(ReadPayload[100]));
      Tx.Commit();
    finally
      Tx.Rollback();
    end;
  finally
    Db.Close();
  end;
end;

procedure TSuzuneDatabaseTest.TestRollbackDiscardsChanges();
var
  Db: TSuzuneDatabase;
  Tx: TSuzuneTransaction;
  Buf: TPageBuffer;
  Payload: TPagePayload;
  PageNo: TPageNo;
  Meta: TMetaPage;
  Caught: Boolean;
begin
  FillByte(Payload, SizeOf(Payload), 77);

  Db := TSuzuneDatabase.Create(FPath);
  try
    Tx := Db.BeginWrite();
    try
      PageNo := Tx.AllocatePage();
      MakeDataPage(Buf, PageNo, Payload);
      Tx.WritePage(PageNo, Buf);
      Meta := Tx.MetaInfo();
      AssertEquals('page count before rollback', Int32(3), Int32(Meta.PageCount));
      Tx.Rollback();
    finally
      Tx.Rollback();
    end;

    AssertEquals('rollback wrote no WAL frames', Int32(0), Int32(Db.FrameCount));

    Tx := Db.BeginRead();
    try
      Meta := Tx.MetaInfo();
      AssertEquals('page count after rollback', Int32(2), Int32(Meta.PageCount));
      Caught := False;
      try
        Tx.ReadPage(PageNo, Buf);
      except
        Caught := True;
      end;
      AssertTrue('rolled-back page is not visible', Caught);
      Tx.Rollback();
    finally
      Tx.Rollback();
    end;
  finally
    Db.Close();
  end;
end;

procedure TSuzuneDatabaseTest.TestSnapshotIsolationAndUncommittedInvisibility();
var
  Db: TSuzuneDatabase;
  W: TSuzuneTransaction;
  R1, R2, R3: TSuzuneTransaction;
  PageNo: TPageNo;
begin
  Db := TSuzuneDatabase.Create(FPath);
  try
    // Base commit: page 1 contains 10.
    W := Db.BeginWrite();
    try
      PageNo := W.AllocatePage();
      W.Commit();
    finally
      W.Rollback();
    end;
    WritePageValue(Db, PageNo, 10);

    // Writer starts changing the page, but has not committed.
    W := Db.BeginWrite();
    R1 := Db.BeginRead();
    try
      WritePageValueInTransaction(W, PageNo, 20);
      AssertEquals('uncommitted write is invisible', Int32(10),
        Int32(ReadPageValue(Db, PageNo)));
      W.Commit();
    finally
      W.Rollback();
    end;

    // R1 was pinned before the commit and must still see 10.
    R2 := Db.BeginRead();
    try
      AssertEquals('old snapshot stays pinned', Int32(10),
        Int32(ReadPageByte(R1, PageNo)));
      AssertEquals('new snapshot sees commit', Int32(20),
        Int32(ReadPageByte(R2, PageNo)));
    finally
      R1.Rollback();
      R2.Rollback();
    end;

    // A second commit must not disturb either existing snapshot.
    R1 := Db.BeginRead();
    R2 := Db.BeginRead();
    try
      WritePageValue(Db, PageNo, 30);
      R3 := Db.BeginRead();
      try
        AssertEquals('snapshot 1 unchanged', Int32(20),
          Int32(ReadPageByte(R1, PageNo)));
        AssertEquals('snapshot 2 unchanged', Int32(20),
          Int32(ReadPageByte(R2, PageNo)));
        AssertEquals('newest snapshot sees 30', Int32(30),
          Int32(ReadPageByte(R3, PageNo)));
      finally
        R3.Rollback();
      end;
    finally
      R1.Rollback();
      R2.Rollback();
    end;
  finally
    Db.Close();
  end;
end;

procedure TSuzuneDatabaseTest.TestFreeListPersistsAndReuses();
var
  Db: TSuzuneDatabase;
  Tx: TSuzuneTransaction;
  P1, P2, P3, Reused: TPageNo;
  Meta: TMetaPage;
  Buf: TPageBuffer;
  Payload: TPagePayload;
  I: Int;
  Same: Boolean;
begin
  Db := TSuzuneDatabase.Create(FPath);
  try
    Tx := Db.BeginWrite();
    try
      P1 := Tx.AllocatePage();
      P2 := Tx.AllocatePage();
      P3 := Tx.AllocatePage();
      AssertEquals('allocated three pages', Int32(4), Int32(P3));
      Tx.Commit();
    finally
      Tx.Rollback();
    end;
    AssertTrue('initial pages are allocated', (P1 = 2) and (P2 = 3) and (P3 = 4));

    Tx := Db.BeginWrite();
    try
      Tx.FreePage(P2);
      Meta := Tx.MetaInfo();
      AssertEquals('free count after free', Int32(1), Int32(Meta.FreeCount));
      AssertEquals('free head after free', Int32(P2), Int32(Meta.FreeHead));
      Tx.Commit();
    finally
      Tx.Rollback();
    end;
  finally
    Db.Close();
  end;

  // Reopen and reuse the freed page.
  Db := TSuzuneDatabase.Create(FPath);
  try
    Tx := Db.BeginRead();
    try
      Meta := Tx.MetaInfo();
      AssertEquals('free count after reopen', Int32(1),
        Int32(Meta.FreeCount));
      AssertEquals('free head after reopen', Int32(P2), Int32(Meta.FreeHead));
      Tx.Commit();
    finally
      Tx.Rollback();
    end;

    Tx := Db.BeginWrite();
    try
      Reused := Tx.AllocatePage();
      AssertEquals('freed page is reused', Int32(P2), Int32(Reused));
      Meta := Tx.MetaInfo();
      AssertEquals('free count after reuse', Int32(0), Int32(Meta.FreeCount));
      Tx.Commit();
    finally
      Tx.Rollback();
    end;

    Tx := Db.BeginRead();
    try
      AssertEquals('reused page is data', Int32(Ord(pkData)),
        Int32(Ord(Tx.ReadPage(Reused, Buf))));
      ExtractPayload(Buf, Payload);
      Same := True;
      for I := 0 to High(Payload) do
        if Payload[I] <> 0 then
          Same := False;
      AssertTrue('reused page is zero-filled', Same);
      Tx.Commit();
    finally
      Tx.Rollback();
    end;
  finally
    Db.Close();
  end;
end;

procedure TSuzuneDatabaseTest.TestCheckpoint();
var
  Db: TSuzuneDatabase;
  Tx: TSuzuneTransaction;
  PageNo: TPageNo;
begin
  Db := TSuzuneDatabase.Create(FPath);
  try
    Tx := Db.BeginWrite();
    try
      PageNo := Tx.AllocatePage();
      Tx.Commit();
    finally
      Tx.Rollback();
    end;
    WritePageValue(Db, PageNo, 55);
    AssertTrue('WAL has frames before checkpoint', Db.FrameCount > 0);

    // A live reader prevents the checkpoint.
    Tx := Db.BeginRead();
    try
      AssertFalse('checkpoint blocked by reader', Db.Checkpoint());
      Tx.Commit();
    finally
      Tx.Rollback();
    end;

    AssertTrue('checkpoint succeeds when quiescent', Db.Checkpoint());
    AssertEquals('checkpoint resets the WAL', Int32(0), Int32(Db.FrameCount));
    AssertEquals('data is readable from the main database', Int32(55),
      Int32(ReadPageValue(Db, PageNo)));
  finally
    Db.Close();
  end;

  // Reopen with no WAL; the main file now contains the page.
  Db := TSuzuneDatabase.Create(FPath);
  try
    AssertEquals('reopened main database page', Int32(55),
      Int32(ReadPageValue(Db, PageNo)));
  finally
    Db.Close();
  end;
end;

procedure TSuzuneDatabaseTest.TestLargeBufferedCommitAndRollback();
const
  PageCount = 150;   // more dirty pages than one WAL write chunk
var
  Db: TSuzuneDatabase;
  Tx: TSuzuneTransaction;
  Pages: array of TPageNo;
  I: Int;
  FramesBefore: Int;
  BytesBefore, FileBytes: Int64;
  Ch: TFileChannel;
begin
  SetLength(Pages, PageCount);
  Db := TSuzuneDatabase.Create(FPath);
  try
    Tx := Db.BeginWrite();
    try
      for I := 0 to PageCount - 1 do
      begin
        Pages[I] := Tx.AllocatePage();
        WritePageValueInTransaction(Tx, Pages[I], Byte((I mod 200) + 1));
      end;
      Tx.Commit();
    finally
      Tx.Rollback();
    end;
  finally
    Db.Close();
  end;

  // Reopen: the buffered multi-chunk WAL append must recover completely.
  Db := TSuzuneDatabase.Create(FPath);
  try
    for I := 0 to PageCount - 1 do
      AssertEquals('committed page ' + IntToStr(I),
        Int32((I mod 200) + 1), Int32(ReadPageValue(Db, Pages[I])));
    FramesBefore := Db.FrameCount;
    BytesBefore := Db.WalBytes;

    // Rollback after at least one chunk has been flushed to the WAL file.
    Tx := Db.BeginWrite();
    try
      for I := 0 to PageCount - 1 do
        WritePageValueInTransaction(Tx, Pages[I],
          Byte(((I + 50) mod 200) + 1));
      Tx.Rollback();
    finally
      Tx.Rollback();
    end;

    AssertEquals('rollback left committed frame count unchanged',
      Int32(FramesBefore), Int32(Db.FrameCount));
    AssertEquals('rollback restored committed WAL bytes',
      BytesBefore, Db.WalBytes);
    Ch := TFileChannel.Create(FWalPath, caRead, cdOpenExisting);
    try
      FileBytes := Ch.Size();
    finally
      Ch.Close();
    end;
    AssertEquals('flushed uncommitted frames were truncated', BytesBefore,
      FileBytes);
    for I := 0 to PageCount - 1 do
      AssertEquals('page after rollback ' + IntToStr(I),
        Int32((I mod 200) + 1), Int32(ReadPageValue(Db, Pages[I])));
  finally
    Db.Close();
  end;

  // The rollback state is durable across a reopen.
  Db := TSuzuneDatabase.Create(FPath);
  try
    AssertEquals('reopened page after rollback', Int32(1),
      Int32(ReadPageValue(Db, Pages[0])));
  finally
    Db.Close();
  end;
end;

procedure TSuzuneDatabaseTest.TestRecoveryDiscardsTornCommit();
var
  Db: TSuzuneDatabase;
  Tx: TSuzuneTransaction;
  Ch: TFileChannel;
  PageNo: TPageNo;
  Size: Int64;
begin
  Db := TSuzuneDatabase.Create(FPath);
  try
    Tx := Db.BeginWrite();
    try
      PageNo := Tx.AllocatePage();
      Tx.Commit();
    finally
      Tx.Rollback();
    end;
    WritePageValue(Db, PageNo, 11);   // committed transaction 1
    WritePageValue(Db, PageNo, 22);   // committed transaction 2
  finally
    Db.Close();
  end;

  // Cut the tail of transaction 2's commit frame.
  Ch := TFileChannel.Create(FWalPath, caReadWrite, cdOpenExisting);
  try
    Size := Ch.Size();
    AssertTrue('WAL has frames to truncate', Size > 100);
    Ch.SetSize(Size - 100);
    Ch.Sync(False);
  finally
    Ch.Close();
  end;

  Db := TSuzuneDatabase.Create(FPath);
  try
    // Transaction 2 is gone; transaction 1's value is the last commit.
    AssertEquals('torn commit is discarded', Int32(11),
      Int32(ReadPageValue(Db, PageNo)));

    // The recovered database remains writable.
    WritePageValue(Db, PageNo, 33);
    AssertEquals('database is writable after recovery', Int32(33),
      Int32(ReadPageValue(Db, PageNo)));
  finally
    Db.Close();
  end;
end;

procedure TSuzuneDatabaseTest.TestConcurrentReadersAndWriter();
var
  Db: TSuzuneDatabase;
  Writer: TSuzuneWriterThread;
  Readers: array of TSuzuneReaderThread;
  I: Int;
  PageNo: TPageNo;
  Tx: TSuzuneTransaction;
begin
  Db := TSuzuneDatabase.Create(FPath);
  try
    Tx := Db.BeginWrite();
    try
      PageNo := Tx.AllocatePage();
      Tx.Commit();
    finally
      Tx.Rollback();
    end;
    WritePageValue(Db, PageNo, 1);

    SetLength(Readers, 4);
    for I := 0 to High(Readers) do
      Readers[I] := TSuzuneReaderThread.Create(Db, PageNo, 50);

    Writer := TSuzuneWriterThread.Create(Db, PageNo, 50);
    try
      Writer.Start();
      for I := 0 to High(Readers) do
        Readers[I].Start();

      Writer.WaitFor();
      for I := 0 to High(Readers) do
        Readers[I].WaitFor();

      AssertFalse('writer did not fail', Writer.Failed);
      for I := 0 to High(Readers) do
        AssertFalse('reader did not fail: ' + Readers[I].ErrorMessage,
          Readers[I].Failed);

      AssertTrue('WAL has frames after concurrent commits',
        Db.FrameCount > 0);
    finally
      for I := 0 to High(Readers) do
        Readers[I] := nil;
      Writer := nil;
    end;

    AssertEquals('final page value', Int32(51),
      Int32(ReadPageValue(Db, PageNo)));
    AssertTrue('checkpoint succeeds after workers finish', Db.Checkpoint());
    AssertEquals('value survives checkpoint', Int32(51),
      Int32(ReadPageValue(Db, PageNo)));
  finally
    Db.Close();
  end;
end;

initialization
  RegisterTest(TSuzuneDatabaseTest);

end.
