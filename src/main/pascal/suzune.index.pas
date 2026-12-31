unit Suzune.Index;

// Suzune.Index
// ============
// Helpers for secondary indexes on document fields.
//
// Indexed values are encoded into sortable, type-tagged byte keys:
//
//   0x00                 null
//   0x01, 0/1            boolean
//   0x02 + 8 bytes       number, legacy encoding (sortable IEEE-754 double)
//   0x02 + 8 + 8 bytes   number, exact encoding (sortable double plus an
//                        exact sortable Int64 tiebreak)
//   0x03 + escaped text + 0x00 0x00   string
//   0x04 + 8 bytes       tagged hash for complex values (objects, empty
//                        arrays); queries never produce this
//
// The encoding is prefix-free for equality and preserves order within each
// type, so an index B+tree can answer equality and range lookups directly.
//
// Numbers use one of two encodings, selected per index by the encoding
// version stored in the index definition (see Suzune.Types):
//
//   IndexEncodingLegacy  tag 0x02 + sortable Float64. Kept so index trees
//                        built by older versions of SuzuDB remain readable
//                        until they are rebuilt. Distinct integers beyond
//                        2^53 that round to the same Float64 share a key.
//   IndexEncodingExact   tag 0x02 + sortable Float64 + sortable Int64.
//                        The float part gives the numeric order; the Int64
//                        tiebreak orders values that round to the same
//                        Float64. It is the offset from the bucket's integer
//                        anchor: for ordinary integer values, from the
//                        rounded float's integer value; for integers around
//                        2^63, from 2^63-1024; and for the float 2^63 itself
//                        it is 1024. Integral floats share a key with the
//                        equal integer, distinct integers that round to one
//                        Float64 stay distinct and correctly ordered, and
//                        non-integral floats cannot collide with integers
//                        because their float parts differ.
//
// New indexes are created with the current encoding. Legacy indexes keep
// their old encoding for queries and maintenance; RebuildIndex rewrites them
// with the current encoding. Range scans still treat the encoded boundary
// inclusively and rely on full filter verification.
//
// Each index B+tree maps one encoded value to a posting list: an encoded
// TValueArray of document keys ('s...' or 'n...').
//
// A composite index concatenates the encoded values of its fields. Each
// scalar encoding is itself prefix-free, so the concatenation is prefix-free
// and preserves lexicographic field order. A leading equality prefix can
// therefore be found with a prefix scan, and a range on the next field can
// be checked against the remaining bytes.
//
// Field contributions are complete: a missing field is encoded as null,
// array fields contribute one key per scalar element (multikey, with nested
// arrays flattened recursively), and objects or empty arrays contribute a
// fixed-size tagged hash. A composite index therefore produces the Cartesian
// product of its fields' contributions, which keeps prefix scans complete
// even when later fields are missing, arrays or objects.
//
// Index keys fit in a B+tree key, so string values whose encoded key would
// exceed IndexMaxKeyLength bytes are rejected when indexing; the same limit
// applies to a whole composite key.

interface

uses
  SysUtils, Classes, Json.Types, Suzune.Types;

const
  IndexMaxKeyLength = 1024;
  IndexTagNumber = 2;
  IndexTagComplex = 4;
  MaxCompositeIndexKeysPerDoc = 256;

// Encode one scalar JSON value as an index key. Returns False for objects,
// arrays, and nil. AEncodingVersion selects the numeric key encoding; it
// must be IndexEncodingLegacy or IndexEncodingExact.
function TryEncodeIndexValue(AValue: TJSONData; out AKey: string;
  AEncodingVersion: Int = IndexEncodingCurrent): Boolean;

// Encoded index key shared by missing fields and explicit null values.
function NullIndexKey(): string;

// Return the distinct encoded keys contributed by ADoc at AFieldPath.
// A missing field contributes null, a scalar contributes one key, an array
// contributes one key per scalar element (nested arrays are flattened, and
// object elements are hashed), and an object contributes a tagged hash.
function EncodeIndexFieldValues(ADoc: TJSONObject;
  const AFieldPath: string;
  AEncodingVersion: Int = IndexEncodingCurrent): TStringList;

// Return the composite index keys for ADoc. For one field this is the same
// as EncodeIndexFieldValues. For multiple fields it is the Cartesian product
// of each field's contributions (multikey compound indexing). When ASparse
// is True, a document missing any indexed field contributes no keys.
function EncodeCompositeIndexKeys(ADoc: TJSONObject;
  const AFields: array of string; ASparse: Boolean = False;
  AEncodingVersion: Int = IndexEncodingCurrent): TStringList;

// Combine already-encoded per-field keys into a composite index key or a
// prefix of leading equality parts.
function ComposeIndexKey(const AParts: array of string): string;
function ComposeIndexPrefix(const AParts: array of string): string;

// Posting lists encode a set of document keys as a TValueArray of text.
function EncodePostingList(AKeys: TStringList): string;
procedure DecodePostingList(const AData: string; var AKeys: TStringList);

// Bytewise comparison of two binary strings.
function CompareBinary(const A, B: string): Int;

// Sortable big-endian encoding of an IEEE-754 Float64.
function EncodeSortableFloat64(AValue: Float64): string;

implementation

uses
  StrUtils, Math, Suzune.Errors, Suzune.Record, Suzune.Types, Suzune.Keys;

procedure CheckEncodingVersion(AEncodingVersion: Int);
begin
  if (AEncodingVersion <> IndexEncodingLegacy) and
     (AEncodingVersion <> IndexEncodingExact) then
    raise ESuzuneError.Create('Unsupported index encoding version');
end;

function NumericTiebreak(ANumber: TJSONNumber): Int64;
var
  F: Float64;
  I: Int64;
begin
  F := ANumber.AsFloat;
  Result := 0;

  if ANumber.IsInteger then
  begin
    I := ANumber.AsInt64;
    if F = 9223372036854775808.0 then
      // Int64 values that round up to 2^63: order them below the float 2^63.
      Result := I - 9223372036854774784
    else if F >= -9223372036854775808.0 then
    begin
      if F < 9223372036854775808.0 then
      begin
        // Fractions are impossible for an integer converted to Float64,
        // but Frac() keeps the guard safe for non-finite values.
        if Frac(F) = 0.0 then
          Result := I - Trunc(F);
      end;
    end;
    Exit;
  end;

  // The float 2^63 shares its float part with Int64 values that round up
  // to it; give it a tiebreak above all of them.
  if F = 9223372036854775808.0 then
    Result := 1024;
end;

function EncodeNumericIndexKey(ANumber: TJSONNumber;
  AEncodingVersion: Int): string;
var
  Sb: TStringBuilder;
begin
  CheckEncodingVersion(AEncodingVersion);

  Sb := TStringBuilder.Create();
  Sb.AppendByte(IndexTagNumber);
  Sb.Append(EncodeSortableFloat64(ANumber.AsFloat));
  if AEncodingVersion = IndexEncodingExact then
    Sb.Append(EncodeSortableInt64(NumericTiebreak(ANumber)));
  Result := Sb.ToString();
end;

function EncodeSortableFloat64(AValue: Float64): string;
var
  Bits, U: UInt64;
  B: array[0..7] of Byte;
begin
  Move(AValue, Bits, SizeOf(Float64));
  // Normalize -0.0 to +0.0 so equality with 0 finds the same index entry.
  if (Bits and UInt64($7FFFFFFFFFFFFFFF)) = 0 then
    Bits := 0;
  if (Bits and UInt64($8000000000000000)) <> 0 then
    U := not Bits
  else
    U := Bits xor UInt64($8000000000000000);

  B[0] := Byte(U shr 56);
  B[1] := Byte(U shr 48);
  B[2] := Byte(U shr 40);
  B[3] := Byte(U shr 32);
  B[4] := Byte(U shr 24);
  B[5] := Byte(U shr 16);
  B[6] := Byte(U shr 8);
  B[7] := Byte(U);
  SetLength(Result, 8);
  Move(B[0], PByte(PChar(Result))^, 8);
end;

function ComposeIndexPrefix(const AParts: array of string): string;
var
  I, Total: Int;
begin
  Total := 0;
  for I := 0 to High(AParts) do
  begin
    Total := Total + Length(AParts[I]);
    if Total > IndexMaxKeyLength then
      raise ESuzuneError.Create('Composite index key is too long');
  end;

  Result := '';
  for I := 0 to High(AParts) do
    Result := Result + AParts[I];
end;

function ComposeIndexKey(const AParts: array of string): string;
var
  I, Total: Int;
begin
  if Length(AParts) = 0 then
    raise ESuzuneError.Create('Composite index key needs at least one field');

  Total := 0;
  for I := 0 to High(AParts) do
  begin
    Total := Total + Length(AParts[I]);
    if Total > IndexMaxKeyLength then
      raise ESuzuneError.Create('Composite index key is too long');
  end;

  Result := '';
  for I := 0 to High(AParts) do
    Result := Result + AParts[I];
end;

function TryEncodeIndexValue(AValue: TJSONData; out AKey: string;
  AEncodingVersion: Int = IndexEncodingCurrent): Boolean;
var
  Sb: TStringBuilder;
  I: Int;
  B: Byte;
  S: string;
begin
  AKey := '';
  CheckEncodingVersion(AEncodingVersion);
  if AValue = nil then
  begin
    Result := False;
    Exit;
  end;

  case AValue.JSONType of
    jtNull:
      begin
        Sb := TStringBuilder.Create();
        Sb.AppendByte(0);
        AKey := Sb.ToString();
        Result := True;
      end;
    jtBoolean:
      begin
        Sb := TStringBuilder.Create();
        Sb.AppendByte(1);
        if AValue.AsBoolean then
          Sb.AppendByte(1)
        else
          Sb.AppendByte(0);
        AKey := Sb.ToString();
        Result := True;
      end;
    jtNumber:
      begin
        AKey := EncodeNumericIndexKey(TJSONNumber(AValue), AEncodingVersion);
        Result := True;
      end;
    jtString:
      begin
        Sb := TStringBuilder.Create();
        Sb.AppendByte(3);
        S := AValue.AsString;
        for I := 0 to Length(S) - 1 do
        begin
          B := S[I];
          if B = 0 then
          begin
            Sb.AppendByte(0);
            Sb.AppendByte($FF);
          end
          else
            Sb.AppendByte(B);
        end;
        Sb.AppendByte(0);
        Sb.AppendByte(0);
        AKey := Sb.ToString();
        Result := True;
      end;
  else
    Result := False;
  end;

  if Result and (Length(AKey) > IndexMaxKeyLength) then
  begin
    AKey := '';
    raise ESuzuneError.Create(
      'Indexed string value is too long for a B+tree index key');
  end;
end;

function NullIndexKey(): string;
var
  Sb: TStringBuilder;
begin
  Sb := TStringBuilder.Create();
  Sb.AppendByte(0);
  Result := Sb.ToString();
end;

function EncodeComplexKey(AValue: TJSONData): string;
var
  S: string;
  I, Shift: Int;
  H: UInt64;
  B: Byte;
  Sb: TStringBuilder;
begin
  S := AValue.AsJSON();
  H := UInt64($CBF29CE484222325);
  for I := 0 to Length(S) - 1 do
  begin
    B := S[I];
    H := H xor UInt64(B);
    H := H * UInt64($100000001B3);
  end;

  Sb := TStringBuilder.Create();
  Sb.AppendByte(IndexTagComplex);
  Shift := 56;
  while Shift >= 0 do
  begin
    Sb.AppendByte(Byte(H shr Shift));
    Dec(Shift, 8);
  end;
  Result := Sb.ToString();
end;

procedure AddArrayContributions(AArr: TJSONArray; AResult: TStringList;
  AEncodingVersion: Int);
var
  I: Int;
  Child: TJSONData;
  Key: string;
begin
  if AArr.Count = 0 then
  begin
    AResult.Add(EncodeComplexKey(AArr));
    Exit;
  end;

  for I := 0 to AArr.Count - 1 do
  begin
    Child := AArr[I];
    if Child.JSONType = jtArray then
      // Range comparisons recurse into nested arrays, so flatten scalar
      // elements into multikey contributions.
      AddArrayContributions(TJSONArray(Child), AResult, AEncodingVersion)
    else if TryEncodeIndexValue(Child, Key, AEncodingVersion) then
      AResult.Add(Key)
    else
      AResult.Add(EncodeComplexKey(Child));
  end;
end;

function EncodeFieldContributions(AValue: TJSONData;
  AEncodingVersion: Int): TStringList;
var
  ResultList: TStringList;
  Key: string;
begin
  CheckEncodingVersion(AEncodingVersion);
  ResultList := TStringList.Create();
  ResultList.Sorted := True;
  ResultList.Duplicates := dupIgnore;

  if AValue = nil then
  begin
    ResultList.Add(NullIndexKey());
    Result := ResultList;
    Exit;
  end;

  if AValue.JSONType = jtArray then
  begin
    AddArrayContributions(TJSONArray(AValue), ResultList, AEncodingVersion);
    Result := ResultList;
    Exit;
  end;

  if TryEncodeIndexValue(AValue, Key, AEncodingVersion) then
    ResultList.Add(Key)
  else
    ResultList.Add(EncodeComplexKey(AValue));
  Result := ResultList;
end;

function EncodeIndexFieldValues(ADoc: TJSONObject;
  const AFieldPath: string;
  AEncodingVersion: Int = IndexEncodingCurrent): TStringList;
begin
  Result := EncodeFieldContributions(ADoc.FindPath(AFieldPath),
    AEncodingVersion);
end;

function EncodeCompositeIndexKeys(ADoc: TJSONObject;
  const AFields: array of string; ASparse: Boolean = False;
  AEncodingVersion: Int = IndexEncodingCurrent): TStringList;
var
  I, J, K: Int;
  FieldValues, Combos, NewCombos: TStringList;
  Prefix, Key: string;
  Overflow: Boolean;
begin
  CheckEncodingVersion(AEncodingVersion);
  if Length(AFields) = 0 then
    raise ESuzuneError.Create('Index must have at least one field');
  if ASparse then
    for I := 0 to High(AFields) do
      if ADoc.FindPath(AFields[I]) = nil then
      begin
        Result := TStringList.Create();
        Exit;
      end;
  if Length(AFields) = 1 then
  begin
    Result := EncodeFieldContributions(ADoc.FindPath(AFields[0]),
      AEncodingVersion);
    Exit;
  end;

  Combos := TStringList.Create();
  Combos.Add('');

  for I := 0 to High(AFields) do
  begin
    FieldValues := EncodeFieldContributions(ADoc.FindPath(AFields[I]),
      AEncodingVersion);
    NewCombos := TStringList.Create();
    Overflow := False;
    for J := 0 to Combos.Count - 1 do
    begin
      Prefix := Combos[J];
      for K := 0 to FieldValues.Count - 1 do
      begin
        Key := Prefix + FieldValues[K];
        if Length(Key) > IndexMaxKeyLength then
          raise ESuzuneError.Create('Composite index key is too long');
        NewCombos.Add(Key);
        if NewCombos.Count > MaxCompositeIndexKeysPerDoc then
        begin
          Overflow := True;
          Break;
        end;
      end;
      if Overflow then Break;
    end;
    if Overflow then
      raise ESuzuneError.Create(
        'Document produces too many composite index entries');
    Combos := NewCombos;
  end;

  Result := TStringList.Create();
  Result.Sorted := True;
  Result.Duplicates := dupIgnore;
  for I := 0 to Combos.Count - 1 do
    Result.Add(Combos[I]);
end;

function EncodePostingList(AKeys: TStringList): string;
var
  Values: TValueArray;
  Sorted: TStringList;
  I: Int;
begin
  Sorted := TStringList.Create();
  Sorted.Sorted := True;
  Sorted.Duplicates := dupIgnore;
  for I := 0 to AKeys.Count - 1 do
    Sorted.Add(AKeys[I]);

  SetLength(Values, Sorted.Count);
  for I := 0 to Sorted.Count - 1 do
    Values[I] := TextValue(Sorted[I]);
  Result := EncodeValues(Values);
end;

procedure DecodePostingList(const AData: string; var AKeys: TStringList);
var
  Values: TValueArray;
  I: Int;
begin
  DecodeValues(AData, Values);
  for I := 0 to High(Values) do
  begin
    if Values[I].Kind <> vkText then
      raise ESuzuneCorruptError.Create('Index posting list has a non-text entry');
    AKeys.Add(Values[I].Data);
  end;
end;

function CompareBinary(const A, B: string): Int;
var
  I, N: Int;
  AB, BB: Byte;
begin
  if Length(A) < Length(B) then
    N := Length(A)
  else
    N := Length(B);

  for I := 0 to N - 1 do
  begin
    AB := A[I];
    BB := B[I];
    if AB < BB then
    begin
      Result := -1;
      Exit;
    end;
    if AB > BB then
    begin
      Result := 1;
      Exit;
    end;
  end;

  if Length(A) < Length(B) then
    Result := -1
  else if Length(A) > Length(B) then
    Result := 1
  else
    Result := 0;
end;

end.
