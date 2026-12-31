unit Suzune.Keys;

// Suzune.Keys
// ===========
// Small key-encoding helpers shared by row tables and document collections.

interface

uses
  Suzune.Types;

// Encode a signed 64-bit integer as 8 bytes whose unsigned lexicographic
// order equals the numeric order. The sign bit is flipped at the top bit.
function EncodeSortableInt64(AValue: Int64): string;
function DecodeSortableInt64(const AKey: string): Int64;

implementation

uses
  SysUtils, Suzune.Errors;

function EncodeSortableInt64(AValue: Int64): string;
var
  U: UInt64;
  Buf: array[0..7] of Byte;
begin
  U := UInt64(AValue) xor UInt64($8000000000000000);
  Buf[0] := Byte(U shr 56);
  Buf[1] := Byte(U shr 48);
  Buf[2] := Byte(U shr 40);
  Buf[3] := Byte(U shr 32);
  Buf[4] := Byte(U shr 24);
  Buf[5] := Byte(U shr 16);
  Buf[6] := Byte(U shr 8);
  Buf[7] := Byte(U);
  SetLength(Result, 8);
  Move(Buf[0], PByte(PChar(Result))^, 8);
end;

function DecodeSortableInt64(const AKey: string): Int64;
var
  U: UInt64;
  B: array[0..7] of Byte;
begin
  if Length(AKey) <> 8 then
    raise ESuzuneCorruptError.Create('Sortable integer key has the wrong length');
  Move(PByte(PChar(AKey))^, B[0], 8);
  U := (UInt64(B[0]) shl 56) or (UInt64(B[1]) shl 48) or
       (UInt64(B[2]) shl 40) or (UInt64(B[3]) shl 32) or
       (UInt64(B[4]) shl 24) or (UInt64(B[5]) shl 16) or
       (UInt64(B[6]) shl 8) or UInt64(B[7]);
  U := U xor UInt64($8000000000000000);
  Result := Int64(U);
end;

end.
