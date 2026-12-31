unit Suzune.Page;

// Suzune.Page
// ===========
// The SuzuDB page format: 4096-byte pages with a 16-byte checksummed
// header, plus the meta page (page 0) that records the database's page
// count, free-list state and identity.

interface

uses
  SysUtils, Compression.Checksums, Suzune.Errors, Suzune.Types;

type
  // The logical contents of the meta page (page 0).
  TMetaPage = record
    PageCount: TPageNo;
    FreeHead: TPageNo;
    FreeCount: TPageNo;
    ChangeCounter: UInt64;
    DatabaseId: UInt64;
  end;

function ComputePageChecksum(const ABuf: TPageBuffer): UInt32;
procedure StampPageHeader(var ABuf: TPageBuffer; APageNo: TPageNo;
  AKind: TPageKind);
procedure SealPage(var ABuf: TPageBuffer);

// Verify magic, page number, and checksum, and return the stored kind.
function ValidatePage(const ABuf: TPageBuffer;
  AExpectedPageNo: TPageNo): TPageKind;

// Build a complete data/meta/free page image.
procedure MakePage(var ABuf: TPageBuffer; APageNo: TPageNo; AKind: TPageKind;
  const APayload: TPagePayload);
procedure MakeDataPage(var ABuf: TPageBuffer; APageNo: TPageNo;
  const APayload: TPagePayload);
procedure MakeFreePage(var ABuf: TPageBuffer; APageNo, ANextFree: TPageNo);
procedure ExtractPayload(const APage: TPageBuffer; var APayload: TPagePayload);

// Build and validate the meta page.
procedure MakeMetaPage(var ABuf: TPageBuffer; const AMeta: TMetaPage);
function ReadMetaPage(const ABuf: TPageBuffer): TMetaPage;

implementation

function ComputePageChecksum(const ABuf: TPageBuffer): UInt32;
begin
  Result := Crc32cUpdateBuf(0, @ABuf[0], PageChecksumOffset);
  Result := Crc32cUpdateBuf(Result, @ABuf[SuzunePageHeaderSize],
    SuzunePageSize - SuzunePageHeaderSize);
end;

procedure StampPageHeader(var ABuf: TPageBuffer; APageNo: TPageNo;
  AKind: TPageKind);
begin
  WriteUInt32LE(ABuf, PageMagicOffset, SuzunePageMagic);
  WriteUInt32LE(ABuf, PageKindOffset, UInt32(Ord(AKind)));
  WriteUInt32LE(ABuf, PageNumberOffset, APageNo);
  WriteUInt32LE(ABuf, PageChecksumOffset, 0);
end;

procedure SealPage(var ABuf: TPageBuffer);
begin
  WriteUInt32LE(ABuf, PageChecksumOffset, ComputePageChecksum(ABuf));
end;

function ValidatePage(const ABuf: TPageBuffer;
  AExpectedPageNo: TPageNo): TPageKind;
var
  KindValue: UInt32;
begin
  if ReadUInt32LE(ABuf, PageMagicOffset) <> SuzunePageMagic then
    raise ESuzuneCorruptError.Create('Page ' + IntToStr(AExpectedPageNo) +
      ' has an invalid magic');

  if ReadUInt32LE(ABuf, PageNumberOffset) <> AExpectedPageNo then
    raise ESuzuneCorruptError.Create('Page ' + IntToStr(AExpectedPageNo) +
      ' carries the wrong page number');

  if ReadUInt32LE(ABuf, PageChecksumOffset) <> ComputePageChecksum(ABuf) then
    raise ESuzuneCorruptError.Create('Page ' + IntToStr(AExpectedPageNo) +
      ' failed its checksum');

  KindValue := ReadUInt32LE(ABuf, PageKindOffset);
  if KindValue = UInt32(Ord(pkMeta)) then
    Result := pkMeta
  else if KindValue = UInt32(Ord(pkFree)) then
    Result := pkFree
  else if KindValue = UInt32(Ord(pkData)) then
    Result := pkData
  else
    raise ESuzuneCorruptError.Create('Page ' + IntToStr(AExpectedPageNo) +
      ' has an unknown kind');
end;

procedure MakePage(var ABuf: TPageBuffer; APageNo: TPageNo; AKind: TPageKind;
  const APayload: TPagePayload);
begin
  FillByte(ABuf, SizeOf(ABuf), 0);
  Move(APayload[0], ABuf[SuzunePageHeaderSize], SuzunePagePayloadSize);
  StampPageHeader(ABuf, APageNo, AKind);
  SealPage(ABuf);
end;

procedure MakeDataPage(var ABuf: TPageBuffer; APageNo: TPageNo;
  const APayload: TPagePayload);
begin
  MakePage(ABuf, APageNo, pkData, APayload);
end;

procedure MakeFreePage(var ABuf: TPageBuffer; APageNo, ANextFree: TPageNo);
var
  Payload: TPagePayload;
begin
  FillByte(Payload, SizeOf(Payload), 0);
  WriteUInt32LE(Payload, FreeNextOffset, ANextFree);
  MakePage(ABuf, APageNo, pkFree, Payload);
end;

procedure ExtractPayload(const APage: TPageBuffer; var APayload: TPagePayload);
begin
  Move(APage[SuzunePageHeaderSize], APayload[0], SuzunePagePayloadSize);
end;

procedure MakeMetaPage(var ABuf: TPageBuffer; const AMeta: TMetaPage);
var
  Payload: TPagePayload;
  I: Int;
begin
  FillByte(Payload, SizeOf(Payload), 0);
  for I := 0 to 7 do
    Payload[MetaFileMagicOffset + I] := SuzuneFileMagic[I];
  WriteUInt32LE(Payload, MetaVersionOffset, SuzuneFormatVersion);
  WriteUInt32LE(Payload, MetaPageSizeOffset, SuzunePageSize);
  WriteUInt32LE(Payload, MetaPageCountOffset, AMeta.PageCount);
  WriteUInt32LE(Payload, MetaFreeHeadOffset, AMeta.FreeHead);
  WriteUInt32LE(Payload, MetaFreeCountOffset, AMeta.FreeCount);
  WriteUInt64LE(Payload, MetaChangeCounterOffset, AMeta.ChangeCounter);
  WriteUInt64LE(Payload, MetaDatabaseIdOffset, AMeta.DatabaseId);
  MakePage(ABuf, SuzuneMetaPageNo, pkMeta, Payload);
end;

function ReadMetaPage(const ABuf: TPageBuffer): TMetaPage;
var
  Kind: TPageKind;
  I: Int;
  Payload: TPagePayload;
begin
  Kind := ValidatePage(ABuf, SuzuneMetaPageNo);
  if Kind <> pkMeta then
    raise ESuzuneCorruptError.Create('Page 0 is not a meta page');

  ExtractPayload(ABuf, Payload);

  for I := 0 to 7 do
    if Payload[MetaFileMagicOffset + I] <> SuzuneFileMagic[I] then
      raise ESuzuneCorruptError.Create('Database file magic is invalid');

  if ReadUInt32LE(Payload, MetaVersionOffset) <> SuzuneFormatVersion then
    raise ESuzuneCorruptError.Create('Unsupported database format version');

  if ReadUInt32LE(Payload, MetaPageSizeOffset) <> SuzunePageSize then
    raise ESuzuneCorruptError.Create('Unsupported database page size');

  Result.PageCount := ReadUInt32LE(Payload, MetaPageCountOffset);
  Result.FreeHead := ReadUInt32LE(Payload, MetaFreeHeadOffset);
  Result.FreeCount := ReadUInt32LE(Payload, MetaFreeCountOffset);
  Result.ChangeCounter := ReadUInt64LE(Payload, MetaChangeCounterOffset);
  Result.DatabaseId := ReadUInt64LE(Payload, MetaDatabaseIdOffset);

  if Result.PageCount = 0 then
    raise ESuzuneCorruptError.Create('Database page count is zero');

  if (Result.FreeHead <> 0) and (Result.FreeHead >= Result.PageCount) then
    raise ESuzuneCorruptError.Create('Database free-list head is out of range');

  if Result.FreeHead = 0 then
  begin
    if Result.FreeCount <> 0 then
      raise ESuzuneCorruptError.Create('Database free-list count without a head');
  end
  else if Result.FreeCount = 0 then
    raise ESuzuneCorruptError.Create('Database free-list head without a count');

  if Result.DatabaseId = 0 then
    raise ESuzuneCorruptError.Create('Database has no identity');
end;

end.
