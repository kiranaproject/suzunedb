unit Suzune.Pager;

// Suzune.Pager
// ============
// Raw main-database file access for SuzuDB.
//
// This layer knows only about 4096-byte pages: it opens the file, reads a
// page (validating its magic, page number and CRC-32C checksum), writes a
// complete page image, and resizes the file. The meta page (page 0), the
// free list, the WAL and transaction semantics live above it; the pager
// itself is the durable main file that checkpoints write to.

interface

uses
  SysUtils, IO.Channels, Suzune.Errors, Suzune.Types, Suzune.Page;

type
  TSuzunePager = class
  private
    FPath: string;
    FChannel: TFileChannel;
    FReadOnly: Boolean;
    FClosed: Boolean;
    function GetIsOpen(): Boolean;
    procedure CheckOpen();
  public
    constructor Create(const APath: string; ACreateIfMissing: Boolean = True;
      AReadOnly: Boolean = False);
    destructor Destroy(); override;

    procedure Close();
    procedure Sync();
    // Main-database file advisory lock. Read-only pagers can hold a shared
    // lock; writable pagers hold an exclusive one. A read-only pager rejects
    // an exclusive request.
    function TryLock(AExclusive: Boolean): Boolean;
    procedure Unlock();

    // Number of whole pages currently in the file (file size / page size).
    function FilePageCount(): TPageNo;
    function FileSizeBytes(): Int64;

    // Truncate or extend the file to exactly ANewCount pages. New space is
    // zero-filled by the file system. Checkpoint extends first and then writes
    // the pages, so a crash leaves a padded file the old meta page does not
    // reference rather than a meta page claiming unwritten pages.
    procedure SetFilePageCount(ANewCount: TPageNo);

    // Read a full page image, verifying its header and checksum.
    function ReadPage(APageNo: TPageNo; var APage: TPageBuffer): TPageKind;

    // Write a complete, already stamped page image. The page is validated
    // first so a malformed image never reaches the database file.
    procedure WritePage(APageNo: TPageNo; const APage: TPageBuffer);

    property Path: string read FPath;
    property IsOpen: Boolean read GetIsOpen;
    property ReadOnly: Boolean read FReadOnly;
  end;

implementation

constructor TSuzunePager.Create(const APath: string;
  ACreateIfMissing: Boolean = True; AReadOnly: Boolean = False);
begin
  inherited Create();
  FPath := APath;
  FReadOnly := AReadOnly;
  FClosed := False;
  if AReadOnly then
    FChannel := TFileChannel.Create(APath, caRead, cdOpenExisting)
  else if ACreateIfMissing then
    FChannel := TFileChannel.Create(APath, caReadWrite, cdOpenOrCreate)
  else
    FChannel := TFileChannel.Create(APath, caReadWrite, cdOpenExisting);
end;

destructor TSuzunePager.Destroy();
begin
  try
    Close();
  except
  end;
  inherited Destroy();
end;

procedure TSuzunePager.Close();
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

procedure TSuzunePager.CheckOpen();
begin
  if FClosed or (FChannel = nil) then
    raise ESuzuneStateError.Create('Database pager is closed');
end;

procedure TSuzunePager.Sync();
begin
  CheckOpen();
  if FReadOnly then
    raise ESuzuneStateError.Create('Cannot sync a read-only database pager');
  FChannel.Sync(False);
end;

function TSuzunePager.TryLock(AExclusive: Boolean): Boolean;
begin
  CheckOpen();
  if FReadOnly and AExclusive then
    raise ESuzuneStateError.Create(
      'Cannot take an exclusive lock on a read-only database pager');
  Result := FChannel.TryLock(AExclusive);
end;

procedure TSuzunePager.Unlock();
begin
  CheckOpen();
  FChannel.Unlock();
end;

function TSuzunePager.GetIsOpen(): Boolean;
begin
  Result := (not FClosed) and (FChannel <> nil) and FChannel.IsOpen;
end;

function TSuzunePager.FileSizeBytes(): Int64;
begin
  CheckOpen();
  Result := FChannel.Size();
end;

function TSuzunePager.FilePageCount(): TPageNo;
begin
  CheckOpen();
  Result := TPageNo(FChannel.Size() div SuzunePageSize);
end;

procedure TSuzunePager.SetFilePageCount(ANewCount: TPageNo);
begin
  CheckOpen();
  if FReadOnly then
    raise ESuzuneStateError.Create('Cannot resize a read-only database pager');
  FChannel.SetSize(Int64(ANewCount) * Int64(SuzunePageSize));
end;

function TSuzunePager.ReadPage(APageNo: TPageNo;
  var APage: TPageBuffer): TPageKind;
begin
  CheckOpen();
  if APageNo >= FilePageCount() then
    raise ESuzunePageError.Create('Page number out of range: ' +
      IntToStr(APageNo));

  FChannel.ReadFullyAt(Int64(APageNo) * Int64(SuzunePageSize), @APage[0],
    SuzunePageSize);
  Result := ValidatePage(APage, APageNo);
end;

procedure TSuzunePager.WritePage(APageNo: TPageNo; const APage: TPageBuffer);
begin
  CheckOpen();
  if FReadOnly then
    raise ESuzuneStateError.Create('Cannot write a read-only database pager');
  ValidatePage(APage, APageNo);
  FChannel.WriteAt(Int64(APageNo) * Int64(SuzunePageSize), @APage[0],
    SuzunePageSize);
end;

end.
