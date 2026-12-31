unit Suzune.Types;

// Suzune.Types
// ============
// On-disk constants and layout shared by the SuzuDB storage engine.
//
// File layout
// -----------
// Every database file is a whole number of 4096-byte pages.
//
//   page 0            the meta page (file header)
//   page 1            the catalog page (schema and index catalog roots)
//   pages 2..N-1      data pages allocated by the storage engine
//
// A page starts with a 16-byte header:
//
//   0..3    magic, little-endian $555A5553 ("SUZU")
//   4..7    page kind, UInt32
//   8..11   page number, UInt32 (guards against misdirected reads)
//   12..15  CRC-32C over bytes 0..11 and 16..4095
//
// The meta page payload (offsets below are relative to the payload, which
// starts at byte 16 of the page):
//
//   0..7    file magic "SUZUNEDB"
//   8..11   format version
//   12..15  page size
//   16..19  page count (includes the meta page)
//   20..23  free-list head page (0 = none)
//   24..27  free-list page count
//   28..35  change counter (bumped on every meta-page mutation)
//   36..43  database id (random, ties a WAL file to its database)
//
// Page 0 is never handed out by the allocator. Page numbers fit in a
// UInt32: 4096-byte pages give a 16 TiB addressing limit.

interface

const
  SuzunePageSize = 4096;
  SuzunePageHeaderSize = 16;
  SuzunePagePayloadSize = SuzunePageSize - SuzunePageHeaderSize;
  SuzuneFormatVersion = 2;

  // Page header offsets.
  PageMagicOffset = 0;
  PageKindOffset = 4;
  PageNumberOffset = 8;
  PageChecksumOffset = 12;

  // "SUZU" in little-endian byte order.
  SuzunePageMagic = $555A5553;

  // Page 0 is the meta page and is never a normal data page.
  SuzuneMetaPageNo = 0;

  // Meta page payload offsets.
  MetaFileMagicOffset = 0;
  MetaVersionOffset = 8;
  MetaPageSizeOffset = 12;
  MetaPageCountOffset = 16;
  MetaFreeHeadOffset = 20;
  MetaFreeCountOffset = 24;
  MetaChangeCounterOffset = 28;
  MetaDatabaseIdOffset = 36;

  // Offset within a free page's payload of the next free page number.
  FreeNextOffset = 0;

  // "SUZUNEDB", as bytes.
  SuzuneFileMagic: array[0..7] of Byte = (83, 85, 90, 85, 78, 69, 68, 66);

  // Secondary index key encodings. The value is stored in each index
  // definition so old databases keep using the encoding their trees were
  // built with until the index is rebuilt.
  //
  //   IndexEncodingLegacy  numbers as sortable Float64 only (pre-exact)
  //   IndexEncodingExact   sortable Float64 plus a bucket-relative Int64
  //                        tiebreak that keeps distinct integers exact
  IndexEncodingLegacy = 0;
  IndexEncodingExact = 1;
  IndexEncodingCurrent = IndexEncodingExact;

type
  TPageNo = UInt32;

  TPageBuffer = array[0..SuzunePageSize - 1] of Byte;
  TPagePayload = array[0..SuzunePagePayloadSize - 1] of Byte;
  TByteArray = array of Byte;

  TPageKind = (pkMeta, pkFree, pkData);

// Little-endian helpers. The open-array parameters accept both the static
// page buffers above and dynamic byte arrays.

function ReadUInt32LE(const ABuf: array of Byte; AOffset: Int): UInt32;
procedure WriteUInt32LE(var ABuf: array of Byte; AOffset: Int; AValue: UInt32);
function ReadUInt64LE(const ABuf: array of Byte; AOffset: Int): UInt64;
procedure WriteUInt64LE(var ABuf: array of Byte; AOffset: Int; AValue: UInt64);
function ReadUInt16LE(const ABuf: array of Byte; AOffset: Int): UInt16;
procedure WriteUInt16LE(var ABuf: array of Byte; AOffset: Int; AValue: UInt16);

implementation

function ReadUInt32LE(const ABuf: array of Byte; AOffset: Int): UInt32;
begin
  Result := UInt32(ABuf[AOffset])
    or (UInt32(ABuf[AOffset + 1]) shl 8)
    or (UInt32(ABuf[AOffset + 2]) shl 16)
    or (UInt32(ABuf[AOffset + 3]) shl 24);
end;

procedure WriteUInt32LE(var ABuf: array of Byte; AOffset: Int; AValue: UInt32);
begin
  ABuf[AOffset] := Byte(AValue and $FF);
  ABuf[AOffset + 1] := Byte((AValue shr 8) and $FF);
  ABuf[AOffset + 2] := Byte((AValue shr 16) and $FF);
  ABuf[AOffset + 3] := Byte((AValue shr 24) and $FF);
end;

function ReadUInt64LE(const ABuf: array of Byte; AOffset: Int): UInt64;
begin
  Result := UInt64(ReadUInt32LE(ABuf, AOffset))
    or (UInt64(ReadUInt32LE(ABuf, AOffset + 4)) shl 32);
end;

procedure WriteUInt64LE(var ABuf: array of Byte; AOffset: Int; AValue: UInt64);
begin
  WriteUInt32LE(ABuf, AOffset, UInt32(AValue and $FFFFFFFF));
  WriteUInt32LE(ABuf, AOffset + 4, UInt32(AValue shr 32));
end;

function ReadUInt16LE(const ABuf: array of Byte; AOffset: Int): UInt16;
begin
  Result := UInt16(ABuf[AOffset]) or (UInt16(ABuf[AOffset + 1]) shl 8);
end;

procedure WriteUInt16LE(var ABuf: array of Byte; AOffset: Int; AValue: UInt16);
begin
  ABuf[AOffset] := Byte(AValue and $FF);
  ABuf[AOffset + 1] := Byte((AValue shr 8) and $FF);
end;

end.
