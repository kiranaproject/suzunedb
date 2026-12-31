unit Suzune.Wal;

// Suzune.Wal
// ==========
// Write-ahead log for SuzuDB.
//
// Layout (all integers little-endian):
//
//   WAL header (48 bytes)
//     0..7    magic "SUZWAL01"
//     8..11   format version
//     12..15  page size
//     16..19  salt 1
//     20..23  salt 2
//     24..31  database id (must match the database's meta page)
//     32..35  CRC-32C over bytes 0..31
//     36..47  reserved
//
//   Frame (32-byte header + one 4096-byte page image)
//     0..3    page number
//     4..7    flags (bit 0 = commit frame)
//     8..11   database page count after this commit (0 on non-commit frames)
//     12..15  salt 1
//     16..19  salt 2
//     20..23  CRC-32C over header bytes 0..19
//     24..27  CRC-32C continuing over the page image
//     28..31  reserved
//     32..4127  the complete page image (with its own header and checksum)
//
// A transaction writes all its page frames (flags = 0) and then one commit
// frame (flags = 1, page number 0, no meaningful page data). The commit
// frame records the database page count after the transaction. Recovery
// discards any trailing frames after the last valid commit frame, so a
// torn write can never make half a transaction visible.

interface

uses
  SysUtils, Generics.Collections, IO.Channels, Compression.Checksums,
  Security.Random, Suzune.Errors, Suzune.Types, Suzune.Page;

const
  WalHeaderSize = 48;
  WalFrameHeaderSize = 32;
  WalFrameSize = WalFrameHeaderSize + SuzunePageSize;
  WalVersion = 1;
  WalFlagCommit = 1;

  WalMagicOffset = 0;
  WalVersionOffset = 8;
  WalPageSizeOffset = 12;
  WalSalt1Offset = 16;
  WalSalt2Offset = 20;
  WalDatabaseIdOffset = 24;
  WalChecksumOffset = 32;

  FramePageNoOffset = 0;
  FrameFlagsOffset = 4;
  FrameDbSizeOffset = 8;
  FrameSalt1Offset = 12;
  FrameSalt2Offset = 16;
  FrameChecksum1Offset = 20;
  FrameChecksum2Offset = 24;
  FrameDataOffset = 32;

type
  TWalHeaderBuffer = array[0..WalHeaderSize - 1] of Byte;
  TWalFrameBuffer = array[0..WalFrameSize - 1] of Byte;

  TWalCommit = record
    FrameCount: Int;
    DbSize: TPageNo;
  end;

  TSuzuneWal = class
  private
    FPath: string;
    FChannel: TFileChannel;
    FDatabaseId: UInt64;
    FSalt1: UInt32;
    FSalt2: UInt32;
    FFrameCount: Int;
    FCommittedBytes: Int64;
    FDbSize: TPageNo;
    FIndex: TDictionary<Int64, TList<Int>>;
    FCommits: TList<TWalCommit>;
    FWalPages: TList<TPageNo>;
    FPendingPages: TList<TPageNo>;
    FPendingDbSize: TPageNo;
    FAppending: Boolean;
    FReadOnly: Boolean;
    FClosed: Boolean;
    // Buffered append chunk: encoded frames waiting for one positioned write.
    FWriteBuffer: array of Byte;
    FWriteBufferLen: Int;
    FWriteStartIndex: Int;

    procedure CheckOpen();
    procedure FlushWriteBuffer();
    procedure AppendBufferedFrame(const AFrame: TWalFrameBuffer);
    procedure GenerateSalt();
    procedure BuildHeader(var AHeader: TWalHeaderBuffer; ADatabaseId: UInt64);
    procedure ValidateHeader(const AHeader: TWalHeaderBuffer;
      ADatabaseId: UInt64);
    procedure InitFresh();
    procedure Recover(ATruncate: Boolean);
    procedure AddIndex(APageNo: TPageNo; AFrameIndex: Int);
    procedure BuildFrame(var AFrame: TWalFrameBuffer; APageNo: TPageNo;
      AFlags: UInt32; ADbSize: TPageNo; const APage: TPageBuffer);
  public
    constructor Create(const APath: string; ADatabaseId: UInt64;
      AReadOnly: Boolean = False);
    destructor Destroy(); override;
    procedure Close();

    function FrameCount(): Int;
    // Committed WAL bytes (header plus committed frames); 0 when a read-only
    // open has no WAL file or the file is shorter than the header.
    function Bytes(): Int64;
    function HasCommits(): Boolean;
    function LatestDbSize(): TPageNo;
    function DbSizeAt(ASnapshot: Int; ABaseSize: TPageNo): TPageNo;

    // Frame lookup for page reads at a snapshot (frame count boundary).
    function TryFindFrame(APageNo: TPageNo; ASnapshot: Int;
      out AFrameIndex: Int): Boolean;
    procedure ReadFrame(AFrameIndex: Int; var APage: TPageBuffer);
    function ReadPage(APageNo: TPageNo; ASnapshot: Int;
      var APage: TPageBuffer): Boolean;
    function ReadLatestPage(APageNo: TPageNo;
      var APage: TPageBuffer): Boolean;

    // Pages that have at least one committed WAL frame, for checkpointing.
    function CommittedPageCount(): Int;
    function CommittedPageNo(AIndex: Int): TPageNo;

    // Append protocol. Only one writer may append at a time; the database
    // layer owns that serialisation.
    procedure BeginAppend();
    procedure AppendPage(APageNo: TPageNo; const APage: TPageBuffer);
    procedure WriteCommit(ADbSize: TPageNo);
    procedure PublishCommit();
    procedure RollbackAppend();

    // Checkpoint reset: start a new WAL generation with fresh salts.
    procedure Reset();

    property Path: string read FPath;
  end;

implementation

const
  WalMagic: array[0..7] of Byte = (83, 85, 90, 87, 65, 76, 48, 49);
    // "SUZWAL01" in ASCII.
  // Flush accumulated WAL frames in chunks of this many frames (about
  // 258 KiB at 4096-byte pages). The commit frame and any remaining buffered
  // frames are always written together before the commit fsync.
  WalWriteChunkFrames = 64;

procedure TSuzuneWal.GenerateSalt();
begin
  FillRandomBytes(@FSalt1, SizeOf(FSalt1));
  FillRandomBytes(@FSalt2, SizeOf(FSalt2));
  if (FSalt1 = 0) and (FSalt2 = 0) then
  begin
    FSalt1 := 1;
    FSalt2 := 1;
  end;
end;

procedure TSuzuneWal.BuildHeader(var AHeader: TWalHeaderBuffer;
  ADatabaseId: UInt64);
var
  I: Int;
begin
  FillByte(AHeader, SizeOf(AHeader), 0);
  for I := 0 to 7 do
    AHeader[WalMagicOffset + I] := WalMagic[I];
  WriteUInt32LE(AHeader, WalVersionOffset, WalVersion);
  WriteUInt32LE(AHeader, WalPageSizeOffset, SuzunePageSize);
  WriteUInt32LE(AHeader, WalSalt1Offset, FSalt1);
  WriteUInt32LE(AHeader, WalSalt2Offset, FSalt2);
  WriteUInt64LE(AHeader, WalDatabaseIdOffset, ADatabaseId);
  WriteUInt32LE(AHeader, WalChecksumOffset,
    Crc32cUpdateBuf(0, @AHeader[0], WalChecksumOffset));
end;

procedure TSuzuneWal.ValidateHeader(const AHeader: TWalHeaderBuffer;
  ADatabaseId: UInt64);
var
  I: Int;
begin
  for I := 0 to 7 do
    if AHeader[WalMagicOffset + I] <> WalMagic[I] then
      raise ESuzuneCorruptError.Create('WAL file magic is invalid');

  if ReadUInt32LE(AHeader, WalVersionOffset) <> WalVersion then
    raise ESuzuneCorruptError.Create('Unsupported WAL format version');

  if ReadUInt32LE(AHeader, WalPageSizeOffset) <> SuzunePageSize then
    raise ESuzuneCorruptError.Create('Unsupported WAL page size');

  if ReadUInt32LE(AHeader, WalChecksumOffset) <>
     Crc32cUpdateBuf(0, @AHeader[0], WalChecksumOffset) then
    raise ESuzuneCorruptError.Create('WAL header failed its checksum');

  if ReadUInt64LE(AHeader, WalDatabaseIdOffset) <> ADatabaseId then
    raise ESuzuneCorruptError.Create('WAL belongs to a different database');

  FSalt1 := ReadUInt32LE(AHeader, WalSalt1Offset);
  FSalt2 := ReadUInt32LE(AHeader, WalSalt2Offset);
  if (FSalt1 = 0) and (FSalt2 = 0) then
    raise ESuzuneCorruptError.Create('WAL has an invalid salt');
end;

procedure TSuzuneWal.InitFresh();
var
  Header: TWalHeaderBuffer;
begin
  FIndex.Clear();
  FCommits.Clear();
  FWalPages.Clear();
  FPendingPages.Clear();
  FAppending := False;

  FChannel.SetSize(0);
  GenerateSalt();
  BuildHeader(Header, FDatabaseId);
  FChannel.WriteAt(0, @Header[0], WalHeaderSize);
  FChannel.Sync(False);

  FFrameCount := 0;
  FCommittedBytes := WalHeaderSize;
  FDbSize := 0;
end;

procedure TSuzuneWal.Recover(ATruncate: Boolean);
var
  FileSize: Int64;
  Header: TWalHeaderBuffer;
  Frame: TWalFrameBuffer;
  Page: TPageBuffer;
  TotalFrames: Int;
  Idx: Int;
  FramePageNo: TPageNo;
  FrameFlags: UInt32;
  FrameDbSize: TPageNo;
  Checksum1: UInt32;
  Checksum1Stored: UInt32;
  Checksum2: UInt32;
  Checksum2Stored: UInt32;
  Kind: TPageKind;
  PendingIndex: Int;
  PageNo: TPageNo;
  Commit: TWalCommit;
  Stop: Boolean;
  I: Int;
begin
  FIndex.Clear();
  FCommits.Clear();
  FWalPages.Clear();
  FPendingPages.Clear();
  FAppending := False;
  FFrameCount := 0;
  FCommittedBytes := WalHeaderSize;
  FDbSize := 0;

  FileSize := FChannel.Size();
  if FileSize < WalHeaderSize then
  begin
    if ATruncate then
      InitFresh()
    else
    begin
      FCommittedBytes := 0;
      FFrameCount := 0;
      FDbSize := 0;
    end;
    Exit;
  end;

  FChannel.ReadFullyAt(0, @Header[0], WalHeaderSize);
  ValidateHeader(Header, FDatabaseId);

  TotalFrames := Int((FileSize - WalHeaderSize) div WalFrameSize);
  Stop := False;
  Idx := 0;
  while (Idx < TotalFrames) and (not Stop) do
  begin
    FChannel.ReadFullyAt(WalHeaderSize + Int64(Idx) * WalFrameSize,
      @Frame[0], WalFrameSize);

    if (ReadUInt32LE(Frame, FrameSalt1Offset) <> FSalt1) or
       (ReadUInt32LE(Frame, FrameSalt2Offset) <> FSalt2) then
    begin
      Stop := True;
      Break;
    end;

    Checksum1 := Crc32cUpdateBuf(0, @Frame[0], 20);
    Checksum1Stored := ReadUInt32LE(Frame, FrameChecksum1Offset);
    Checksum2 := Crc32cUpdateBuf(Checksum1, @Frame[FrameDataOffset],
      SuzunePageSize);
    Checksum2Stored := ReadUInt32LE(Frame, FrameChecksum2Offset);
    if (Checksum1Stored <> Checksum1) or (Checksum2Stored <> Checksum2) then
    begin
      Stop := True;
      Break;
    end;

    FramePageNo := ReadUInt32LE(Frame, FramePageNoOffset);
    FrameFlags := ReadUInt32LE(Frame, FrameFlagsOffset);
    FrameDbSize := ReadUInt32LE(Frame, FrameDbSizeOffset);

    if FrameFlags = 0 then
    begin
      // A page frame may only appear before its transaction's commit frame.
      Move(Frame[FrameDataOffset], Page[0], SuzunePageSize);
      Kind := ValidatePage(Page, FramePageNo);
      if FramePageNo = SuzuneMetaPageNo then
      begin
        if Kind <> pkMeta then
        begin
          Stop := True;
          Break;
        end;
      end
      else if Kind = pkMeta then
      begin
        Stop := True;
        Break;
      end;
      FPendingPages.Add(FramePageNo);
    end
    else if FrameFlags = WalFlagCommit then
    begin
      if (FrameDbSize = 0) or (FramePageNo <> 0) then
      begin
        Stop := True;
        Break;
      end;
      if FPendingPages.Count <> (Idx - FFrameCount) then
      begin
        Stop := True;
        Break;
      end;
      // The committed database size must cover every page in the commit.
      for I := 0 to FPendingPages.Count - 1 do
        if FPendingPages[I] >= FrameDbSize then
        begin
          Stop := True;
          Break;
        end;
      if Stop then
        Break;

      for I := 0 to FPendingPages.Count - 1 do
        AddIndex(FPendingPages[I], FFrameCount + I);
      FFrameCount := FFrameCount + FPendingPages.Count + 1;
      FDbSize := FrameDbSize;
      Commit.FrameCount := FFrameCount;
      Commit.DbSize := FDbSize;
      FCommits.Add(Commit);
      FPendingPages.Clear();
    end
    else
    begin
      Stop := True;
      Break;
    end;

    Inc(Idx);
  end;

  // Everything after the last valid commit frame was an incomplete
  // transaction. Drop those frames so the WAL stays clean.
  FCommittedBytes := WalHeaderSize + Int64(FFrameCount) * WalFrameSize;
  if ATruncate and (FChannel.Size() > FCommittedBytes) then
  begin
    FChannel.SetSize(FCommittedBytes);
    FChannel.Sync(False);
  end;
  FPendingPages.Clear();
end;

constructor TSuzuneWal.Create(const APath: string; ADatabaseId: UInt64;
  AReadOnly: Boolean = False);
begin
  inherited Create();
  FPath := APath;
  FDatabaseId := ADatabaseId;
  FReadOnly := AReadOnly;
  FClosed := False;
  FAppending := False;
  FWriteBufferLen := 0;
  FWriteStartIndex := 0;
  FIndex := TDictionary<Int64, TList<Int>>.Create();
  FCommits := TList<TWalCommit>.Create();
  FWalPages := TList<TPageNo>.Create();
  FPendingPages := TList<TPageNo>.Create();

  if FReadOnly then
  begin
    FFrameCount := 0;
    FCommittedBytes := 0;
    FDbSize := 0;
    if FileExists(APath) then
    begin
      FChannel := TFileChannel.Create(APath, caRead, cdOpenExisting);
      if FChannel.Size() < WalHeaderSize then
      begin
        FChannel.Close();
        FChannel := nil;
      end
      else
        Recover(False);
    end
    else
      FChannel := nil;
  end
  else
  begin
    FChannel := TFileChannel.Create(APath, caReadWrite, cdOpenOrCreate);
    if FChannel.Size() < WalHeaderSize then
      InitFresh()
    else
      Recover(True);
  end;
end;

destructor TSuzuneWal.Destroy();
begin
  try
    Close();
  except
  end;
  inherited Destroy();
end;

procedure TSuzuneWal.Close();
begin
  if FClosed then Exit;
  try
    if (FChannel <> nil) and (not FReadOnly) then
      FChannel.Sync(False);
  finally
    if FChannel <> nil then
      FChannel.Close();
    FChannel := nil;
    FClosed := True;
  end;
end;

function TSuzuneWal.FrameCount(): Int;
begin
  Result := FFrameCount;
end;

function TSuzuneWal.Bytes(): Int64;
begin
  Result := FCommittedBytes;
end;

function TSuzuneWal.HasCommits(): Boolean;
begin
  Result := FCommits.Count > 0;
end;

function TSuzuneWal.LatestDbSize(): TPageNo;
begin
  Result := FDbSize;
end;

function TSuzuneWal.DbSizeAt(ASnapshot: Int; ABaseSize: TPageNo): TPageNo;
var
  Lo, Hi, Mid, Best: Int;
  Commit: TWalCommit;
begin
  if FCommits.Count = 0 then
  begin
    Result := ABaseSize;
    Exit;
  end;

  Lo := 0;
  Hi := FCommits.Count - 1;
  Best := -1;
  while Lo <= Hi do
  begin
    Mid := (Lo + Hi) div 2;
    Commit := FCommits[Mid];
    if Commit.FrameCount <= ASnapshot then
    begin
      Best := Mid;
      Lo := Mid + 1;
    end
    else
      Hi := Mid - 1;
  end;

  if Best < 0 then
    Result := ABaseSize
  else
  begin
    Commit := FCommits[Best];
    Result := Commit.DbSize;
  end;
end;

procedure TSuzuneWal.AddIndex(APageNo: TPageNo; AFrameIndex: Int);
var
  Key: Int64;
  List: TList<Int>;
begin
  Key := Int64(APageNo);
  if FIndex.TryGetValue(Key, List) then
    List.Add(AFrameIndex)
  else
  begin
    List := TList<Int>.Create();
    List.Add(AFrameIndex);
    FIndex.Add(Key, List);
    FWalPages.Add(APageNo);
  end;
end;

function TSuzuneWal.TryFindFrame(APageNo: TPageNo; ASnapshot: Int;
  out AFrameIndex: Int): Boolean;
var
  Key: Int64;
  List: TList<Int>;
  Lo, Hi, Mid, Best: Int;
begin
  AFrameIndex := -1;
  Key := Int64(APageNo);
  if not FIndex.TryGetValue(Key, List) then
  begin
    Result := False;
    Exit;
  end;

  Lo := 0;
  Hi := List.Count - 1;
  Best := -1;
  while Lo <= Hi do
  begin
    Mid := (Lo + Hi) div 2;
    if List[Mid] < ASnapshot then
    begin
      Best := List[Mid];
      Lo := Mid + 1;
    end
    else
      Hi := Mid - 1;
  end;

  if Best < 0 then
  begin
    Result := False;
    Exit;
  end;

  AFrameIndex := Best;
  Result := True;
end;

procedure TSuzuneWal.BuildFrame(var AFrame: TWalFrameBuffer; APageNo: TPageNo;
  AFlags: UInt32; ADbSize: TPageNo; const APage: TPageBuffer);
var
  Checksum1: UInt32;
  Checksum2: UInt32;
begin
  FillByte(AFrame, SizeOf(AFrame), 0);
  WriteUInt32LE(AFrame, FramePageNoOffset, APageNo);
  WriteUInt32LE(AFrame, FrameFlagsOffset, AFlags);
  WriteUInt32LE(AFrame, FrameDbSizeOffset, ADbSize);
  WriteUInt32LE(AFrame, FrameSalt1Offset, FSalt1);
  WriteUInt32LE(AFrame, FrameSalt2Offset, FSalt2);
  Move(APage[0], AFrame[FrameDataOffset], SuzunePageSize);

  Checksum1 := Crc32cUpdateBuf(0, @AFrame[0], 20);
  WriteUInt32LE(AFrame, FrameChecksum1Offset, Checksum1);
  Checksum2 := Crc32cUpdateBuf(Checksum1, @AFrame[FrameDataOffset],
    SuzunePageSize);
  WriteUInt32LE(AFrame, FrameChecksum2Offset, Checksum2);
end;

procedure TSuzuneWal.ReadFrame(AFrameIndex: Int; var APage: TPageBuffer);
var
  Frame: TWalFrameBuffer;
  PageNo: UInt32;
  Flags: UInt32;
  Checksum1: UInt32;
  Checksum2: UInt32;
  Page: TPageBuffer;
begin
  CheckOpen();
  FChannel.ReadFullyAt(WalHeaderSize + Int64(AFrameIndex) * WalFrameSize,
    @Frame[0], WalFrameSize);

  if (ReadUInt32LE(Frame, FrameSalt1Offset) <> FSalt1) or
     (ReadUInt32LE(Frame, FrameSalt2Offset) <> FSalt2) then
    raise ESuzuneCorruptError.Create('WAL frame has an invalid salt');

  Checksum1 := Crc32cUpdateBuf(0, @Frame[0], 20);
  Checksum2 := Crc32cUpdateBuf(Checksum1, @Frame[FrameDataOffset],
    SuzunePageSize);
  if (ReadUInt32LE(Frame, FrameChecksum1Offset) <> Checksum1) or
     (ReadUInt32LE(Frame, FrameChecksum2Offset) <> Checksum2) then
    raise ESuzuneCorruptError.Create('WAL frame failed its checksum');

  PageNo := ReadUInt32LE(Frame, FramePageNoOffset);
  Flags := ReadUInt32LE(Frame, FrameFlagsOffset);
  if Flags <> 0 then
    raise ESuzuneCorruptError.Create('WAL frame is not a page frame');

  Move(Frame[FrameDataOffset], Page[0], SuzunePageSize);
  ValidatePage(Page, PageNo);
  Move(Page[0], APage[0], SuzunePageSize);
end;

function TSuzuneWal.ReadPage(APageNo: TPageNo; ASnapshot: Int;
  var APage: TPageBuffer): Boolean;
var
  FrameIndex: Int;
begin
  if not TryFindFrame(APageNo, ASnapshot, FrameIndex) then
  begin
    Result := False;
    Exit;
  end;
  ReadFrame(FrameIndex, APage);
  Result := True;
end;

function TSuzuneWal.ReadLatestPage(APageNo: TPageNo;
  var APage: TPageBuffer): Boolean;
begin
  Result := ReadPage(APageNo, FFrameCount, APage);
end;

function TSuzuneWal.CommittedPageCount(): Int;
begin
  Result := FWalPages.Count;
end;

function TSuzuneWal.CommittedPageNo(AIndex: Int): TPageNo;
begin
  Result := FWalPages[AIndex];
end;

procedure TSuzuneWal.CheckOpen();
begin
  if FClosed or (FChannel = nil) then
    raise ESuzuneStateError.Create('WAL is closed');
end;

procedure TSuzuneWal.FlushWriteBuffer();
begin
  if FWriteBufferLen = 0 then
    Exit;
  FChannel.WriteAt(WalHeaderSize + Int64(FWriteStartIndex) * WalFrameSize,
    @FWriteBuffer[0], FWriteBufferLen);
  Inc(FWriteStartIndex, FWriteBufferLen div WalFrameSize);
  FWriteBufferLen := 0;
end;

procedure TSuzuneWal.AppendBufferedFrame(const AFrame: TWalFrameBuffer);
var
  Capacity: Int;
begin
  if (FWriteBufferLen + WalFrameSize) > Length(FWriteBuffer) then
    FlushWriteBuffer();
  Capacity := Length(FWriteBuffer);
  if FWriteBufferLen + WalFrameSize > Capacity then
    raise ESuzuneStateError.Create('WAL write buffer is not initialised');
  Move(AFrame[0], FWriteBuffer[FWriteBufferLen], WalFrameSize);
  Inc(FWriteBufferLen, WalFrameSize);
  if FWriteBufferLen = Capacity then
    FlushWriteBuffer();
end;

procedure TSuzuneWal.BeginAppend();
begin
  CheckOpen();
  if FReadOnly then
    raise ESuzuneStateError.Create('Cannot append to a read-only WAL');
  if FAppending then
    raise ESuzuneStateError.Create('WAL append already in progress');
  if Length(FWriteBuffer) = 0 then
    SetLength(FWriteBuffer, WalWriteChunkFrames * WalFrameSize);
  FWriteBufferLen := 0;
  FWriteStartIndex := FFrameCount;
  FPendingPages.Clear();
  FAppending := True;
end;

procedure TSuzuneWal.AppendPage(APageNo: TPageNo;
  const APage: TPageBuffer);
var
  Frame: TWalFrameBuffer;
begin
  CheckOpen();
  if FReadOnly then
    raise ESuzuneStateError.Create('Cannot append to a read-only WAL');
  if not FAppending then
    raise ESuzuneStateError.Create('WAL append is not active');
  BuildFrame(Frame, APageNo, 0, 0, APage);
  AppendBufferedFrame(Frame);
  FPendingPages.Add(APageNo);
end;

procedure TSuzuneWal.WriteCommit(ADbSize: TPageNo);
var
  Frame: TWalFrameBuffer;
  ZeroPage: TPageBuffer;
begin
  CheckOpen();
  if FReadOnly then
    raise ESuzuneStateError.Create('Cannot append to a read-only WAL');
  if not FAppending then
    raise ESuzuneStateError.Create('WAL append is not active');
  FillByte(ZeroPage, SizeOf(ZeroPage), 0);
  BuildFrame(Frame, 0, WalFlagCommit, ADbSize, ZeroPage);
  AppendBufferedFrame(Frame);
  // Write the commit frame together with any remaining buffered page frames,
  // then make the whole append durable before publishing it.
  FlushWriteBuffer();
  FChannel.Sync(False);
  FPendingDbSize := ADbSize;
end;

procedure TSuzuneWal.PublishCommit();
var
  I: Int;
  Commit: TWalCommit;
begin
  CheckOpen();
  if FReadOnly then
    raise ESuzuneStateError.Create('Cannot publish to a read-only WAL');
  if not FAppending then
    raise ESuzuneStateError.Create('WAL append is not active');

  for I := 0 to FPendingPages.Count - 1 do
    AddIndex(FPendingPages[I], FFrameCount + I);

  FFrameCount := FFrameCount + FPendingPages.Count + 1;
  FCommittedBytes := WalHeaderSize + Int64(FFrameCount) * WalFrameSize;
  FDbSize := FPendingDbSize;

  Commit.FrameCount := FFrameCount;
  Commit.DbSize := FDbSize;
  FCommits.Add(Commit);

  FPendingPages.Clear();
  FAppending := False;
end;

procedure TSuzuneWal.RollbackAppend();
begin
  if not FAppending then Exit;
  CheckOpen();
  FWriteBufferLen := 0;
  FWriteStartIndex := FFrameCount;
  FPendingPages.Clear();
  FAppending := False;
  // If a chunk or the commit frame reached the file, cut the uncommitted
  // tail back to the last published commit. Nothing to do (and no extra
  // fsync) when buffering never flushed.
  if FChannel.Size() > FCommittedBytes then
  begin
    FChannel.SetSize(FCommittedBytes);
    FChannel.Sync(False);
  end;
end;

procedure TSuzuneWal.Reset();
var
  Header: TWalHeaderBuffer;
begin
  CheckOpen();
  if FReadOnly then
    raise ESuzuneStateError.Create('Cannot reset a read-only WAL');
  if FAppending then
    raise ESuzuneStateError.Create('Cannot reset the WAL during an append');

  GenerateSalt();
  BuildHeader(Header, FDatabaseId);
  // Write the new header first: old frames then fail the salt check, so a
  // crash before the truncate leaves a WAL that recovers to "no commits".
  FChannel.WriteAt(0, @Header[0], WalHeaderSize);
  FChannel.Sync(False);
  FChannel.SetSize(WalHeaderSize);
  FChannel.Sync(False);

  FIndex.Clear();
  FCommits.Clear();
  FWalPages.Clear();
  FPendingPages.Clear();
  FFrameCount := 0;
  FCommittedBytes := WalHeaderSize;
  FDbSize := 0;
  FAppending := False;
  FWriteBufferLen := 0;
  FWriteStartIndex := 0;
end;

end.
