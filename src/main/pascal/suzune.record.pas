unit Suzune.Record;

// Suzune.Record
// =============
// Typed value and record encoding for SuzuDB.
//
// A record is an array of TValue. Its binary form is:
//
//   field count: UInt16
//   then for each field:
//     kind: Byte (0 null, 1 int, 2 float, 3 text, 4 blob)
//     null:   nothing
//     int:    Int64 little-endian (8 bytes)
//     float:  IEEE-754 Float64 (8 bytes, native byte order)
//     text / blob: UInt32 byte length, then the bytes
//
// Text and blob values are byte strings; text is intended to be UTF-8 but
// the codec does not inspect it.

interface

uses
  SysUtils, Suzune.Errors, Suzune.Types;

type
  TValueKind = (vkNull, vkInt, vkFloat, vkText, vkBlob);

  TValue = record
    Kind: TValueKind;
    IntVal: Int64;
    FloatVal: Float64;
    Data: string;
  end;

  TValueArray = array of TValue;

function NullValue(): TValue;
function IntValue(AValue: Int64): TValue;
function FloatValue(AValue: Float64): TValue;
function TextValue(const AValue: string): TValue;
function BlobValue(const AValue: string): TValue;

function EncodeValues(const AValues: TValueArray): string;
procedure DecodeValues(const AData: string; var AValues: TValueArray);

implementation

function NullValue(): TValue;
begin
  Result.Kind := vkNull;
  Result.IntVal := 0;
  Result.FloatVal := 0;
  Result.Data := '';
end;

function IntValue(AValue: Int64): TValue;
begin
  Result.Kind := vkInt;
  Result.IntVal := AValue;
  Result.FloatVal := 0;
  Result.Data := '';
end;

function FloatValue(AValue: Float64): TValue;
begin
  Result.Kind := vkFloat;
  Result.IntVal := 0;
  Result.FloatVal := AValue;
  Result.Data := '';
end;

function TextValue(const AValue: string): TValue;
begin
  Result.Kind := vkText;
  Result.IntVal := 0;
  Result.FloatVal := 0;
  Result.Data := AValue;
end;

function BlobValue(const AValue: string): TValue;
begin
  Result.Kind := vkBlob;
  Result.IntVal := 0;
  Result.FloatVal := 0;
  Result.Data := AValue;
end;

function EncodeValues(const AValues: TValueArray): string;
var
  Total, I, Offset, Len: Int;
  Buf: TByteArray;
begin
  if Length(AValues) > $FFFF then
    raise ESuzuneError.Create('Too many values in a record');

  Total := 2;
  for I := 0 to High(AValues) do
  begin
    Inc(Total); // kind byte
    case AValues[I].Kind of
      vkNull: ;
      vkInt, vkFloat: Inc(Total, 8);
      vkText, vkBlob: Inc(Total, 4 + Length(AValues[I].Data));
    end;
  end;

  SetLength(Buf, Total);
  WriteUInt16LE(Buf, 0, UInt16(Length(AValues)));
  Offset := 2;

  for I := 0 to High(AValues) do
  begin
    Buf[Offset] := Byte(Ord(AValues[I].Kind));
    Inc(Offset);

    case AValues[I].Kind of
      vkNull: ;
      vkInt:
        begin
          WriteUInt64LE(Buf, Offset, UInt64(AValues[I].IntVal));
          Inc(Offset, 8);
        end;
      vkFloat:
        begin
          Move(AValues[I].FloatVal, Buf[Offset], 8);
          Inc(Offset, 8);
        end;
      vkText, vkBlob:
        begin
          Len := Length(AValues[I].Data);
          WriteUInt32LE(Buf, Offset, UInt32(Len));
          Inc(Offset, 4);
          if Len > 0 then
            Move(PByte(PChar(AValues[I].Data))^, Buf[Offset], Len);
          Inc(Offset, Len);
        end;
    end;
  end;

  SetLength(Result, Total);
  if Total > 0 then
    Move(Buf[0], PByte(PChar(Result))^, Total);
end;

procedure DecodeValues(const AData: string; var AValues: TValueArray);
var
  Buf: TByteArray;
  Count, Offset, Len, I: Int;
  KindByte: Byte;
begin
  if Length(AData) < 2 then
    raise ESuzuneCorruptError.Create('Record is too short');

  SetLength(Buf, Length(AData));
  Move(PByte(PChar(AData))^, Buf[0], Length(AData));

  Count := ReadUInt16LE(Buf, 0);
  SetLength(AValues, Count);
  Offset := 2;

  for I := 0 to Count - 1 do
  begin
    if Offset >= Length(Buf) then
      raise ESuzuneCorruptError.Create('Record is truncated');
    KindByte := Buf[Offset];
    Inc(Offset);

    case KindByte of
      0: AValues[I] := NullValue();
      1:
        begin
          if Offset + 8 > Length(Buf) then
            raise ESuzuneCorruptError.Create('Record is truncated');
          AValues[I] := IntValue(Int64(ReadUInt64LE(Buf, Offset)));
          Inc(Offset, 8);
        end;
      2:
        begin
          if Offset + 8 > Length(Buf) then
            raise ESuzuneCorruptError.Create('Record is truncated');
          AValues[I].Kind := vkFloat;
          AValues[I].IntVal := 0;
          AValues[I].Data := '';
          Move(Buf[Offset], AValues[I].FloatVal, 8);
          Inc(Offset, 8);
        end;
      3, 4:
        begin
          if Offset + 4 > Length(Buf) then
            raise ESuzuneCorruptError.Create('Record is truncated');
          Len := Int(ReadUInt32LE(Buf, Offset));
          Inc(Offset, 4);
          if Offset + Len > Length(Buf) then
            raise ESuzuneCorruptError.Create('Record is truncated');
          if KindByte = 3 then
            AValues[I] := TextValue(Copy(AData, Offset, Len))
          else
            AValues[I] := BlobValue(Copy(AData, Offset, Len));
          Inc(Offset, Len);
        end;
    else
      raise ESuzuneCorruptError.Create('Record has an unknown value kind');
    end;
  end;

  if Offset <> Length(Buf) then
    raise ESuzuneCorruptError.Create('Record has trailing bytes');
end;

end.
