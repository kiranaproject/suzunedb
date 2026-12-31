unit Suzune.Filter;

// Suzune.Filter
// =============
// MongoDB-style JSON query predicates for SuzuDB documents.
//
// A filter is a JSON object. Each top-level member either names a field with
// a condition, or is one of the logical operators:
//
//   { "age": { "$gt": 30 } }
//   { "$or": [ { "name": "Ada" }, { "age": { "$lt": 20 } } ] }
//   { "tags": "blue" }                 // matches an array containing "blue"
//
// ValidateFilter checks a parsed filter's grammar and operator operands
// without evaluating it against a document.
//
// Supported field operators: implicit equality, $eq, $ne, $gt, $gte, $lt,
// $lte, $in, $nin, $exists, $not, $size, $regex (with $options), $elemMatch,
// $all and $type. Supported top-level operators: $and, $or, $nor. Field
// paths use dots and are resolved with TJSONObject.FindPath, so nested
// objects and bracket array indices work.
//
// Array fields match scalar conditions if any element matches (as MongoDB
// does). Comparisons only apply between two numbers, two strings, or two
// booleans; mismatched types simply do not match.
// Non-finite numbers (Infinity and NaN, reachable when a JSON exponent
// overflows) still order as numbers, but NaN never satisfies an equality or
// ordering predicate: $eq, $gt, $gte, $lt and $lte do not match it, and it
// sorts after all finite numbers and infinities.
//
// Query operator notes:
//
// - $regex takes a string pattern and an optional "$options" string made of
//   i (ignore case), m (multiline) and s (dot matches newline). It matches
//   string fields and strings inside arrays. A missing, null or non-string
//   field does not match. Invalid patterns, unknown options and non-string
//   operands raise ESuzuneError. The pattern is compiled for each document
//   evaluation, and the planner does not accelerate $regex.
// - $elemMatch requires an object operand and an array field. An operand
//   made only of field operators (for example { "$gt": 5 }) is evaluated
//   against each element; an operand with field names, or the logical
//   $and/$or/$nor operators, is evaluated as a filter against object
//   elements. Missing and non-array fields do not match.
// - $all requires an array operand. Every entry must be present in the field
//   (or in its array elements); an entry of the form { "$elemMatch": ... }
//   is evaluated with $elemMatch. An empty $all matches no documents, and a
//   missing field does not match.
// - $type accepts a type name, an integer BSON-style code, or an array of
//   either. Names: null, bool/boolean, number, int/integer/long,
//   double/float, string, array, object. Codes: 1 (double), 2 (string),
//   3 (object), 4 (array), 8 (bool), 10 (null), 16/18 (integer). Missing
//   fields do not match. An array field also matches when one of its
//   top-level elements has the requested type. Unknown names and codes raise
//   ESuzuneError.
// - $all, $elemMatch, $type and $regex are evaluated without index
//   acceleration.

interface

uses
  SysUtils, Json.Types, Json.Reader, Text.Regex, Suzune.Errors;

// Parse a filter JSON string. An empty string is treated as '{}'.
function ParseFilter(const AJSON: string): TJSONObject;

// Evaluate a filter object against a document object.
function MatchesFilter(ADoc: TJSONObject; AFilter: TJSONObject): Boolean;

// Validate filter syntax, operator names and operator operand shapes without
// evaluating against a document. Raises ESuzuneError for invalid or
// unsupported filters. Useful when a filter is stored for later evaluation
// (for example a partial-index filter) so malformed filters are rejected at
// creation rather than poisoning later writes on an empty collection.
procedure ValidateFilter(AFilter: TJSONObject);

// Convenience: parse both JSON strings and evaluate them.
function MatchesFilterJSON(const ADocJSON, AFilterJSON: string): Boolean;

// True when AObj contains at least one member whose name starts with '$'.
function IsOperatorDocument(AObj: TJSONObject): Boolean;

// Conservative predicate implication used by partial-index planning: True
// when every document matching AQuery is guaranteed to match ARequired.
// ARequired must consist only of top-level equality conditions (implicit
// scalar equality or a sole $eq scalar, including inside $and). Each such
// condition must also be implied by AQuery through an equal top-level/$and
// condition, an $eq operand, or a non-empty $in whose elements all equal the
// required value. All other shapes conservatively return False.
function FilterImplies(AQuery, ARequired: TJSONObject): Boolean;

// Value equality using the same rules as filter equality: numbers compare
// numerically, objects ignore member order, arrays compare in order.
function JSONValuesEqual(A, B: TJSONData): Boolean;

// Total ordering for JSON values, used to sort query results. Missing (nil)
// and null compare equal and sort first, then numbers, strings, objects,
// arrays and booleans.
function CompareJSONValues(A, B: TJSONData): Int;

implementation

const
  // 2^63: the first Float64 above the Int64 range.
  TwoPow63 = 9223372036854775808.0;

type
  TFilterCondition = record
    Name: string;
    Value: TJSONData;
  end;
  TFilterConditionArray = array of TFilterCondition;

// Compare an Int64 with a Float64 by exact mathematical value. Callers guard
// NaN before calling; a NaN passed here falls through to ACmp = 0.
function CompareInt64Float64(AInt: Int64; AFloat: Float64): Int;
var
  Truncated: Int64;
begin
  if AFloat <> AFloat then
  begin
    Result := 0;
    Exit;
  end;
  if AFloat >= TwoPow63 then
  begin
    Result := -1;
    Exit;
  end;
  if AFloat < -TwoPow63 then
  begin
    Result := 1;
    Exit;
  end;

  Truncated := Trunc(AFloat);
  if AInt < Truncated then
    Result := -1
  else if AInt > Truncated then
    Result := 1
  else if AFloat > Float64(Truncated) then
    Result := -1
  else if AFloat < Float64(Truncated) then
    Result := 1
  else
    Result := 0;
end;

// Compare two JSON numbers by exact mathematical value. Integers compare as
// Int64, floats as Float64, and mixed comparisons stay exact instead of
// rounding the integer to Float64.
function CompareNumbers(NA, NB: TJSONNumber): Int;
begin
  if NA.IsInteger and NB.IsInteger then
  begin
    if NA.AsInt64 < NB.AsInt64 then
      Result := -1
    else if NA.AsInt64 > NB.AsInt64 then
      Result := 1
    else
      Result := 0;
    Exit;
  end;

  if (not NA.IsInteger) and (not NB.IsInteger) then
  begin
    if NA.AsFloat < NB.AsFloat then
      Result := -1
    else if NA.AsFloat > NB.AsFloat then
      Result := 1
    else
      Result := 0;
    Exit;
  end;

  if NA.IsInteger then
    Result := CompareInt64Float64(NA.AsInt64, NB.AsFloat)
  else
    Result := -CompareInt64Float64(NB.AsInt64, NA.AsFloat);
end;

function NumbersEqual(NA, NB: TJSONNumber): Boolean;
begin
  if NA.IsInteger and NB.IsInteger then
    Result := NA.AsInt64 = NB.AsInt64
  else if NA.IsInteger or NB.IsInteger then
  begin
    // Mixed int/float: NaN never equals anything.
    if NA.IsInteger then
    begin
      if NB.AsFloat <> NB.AsFloat then
      begin
        Result := False;
        Exit;
      end;
    end
    else
    begin
      if NA.AsFloat <> NA.AsFloat then
      begin
        Result := False;
        Exit;
      end;
    end;
    Result := CompareNumbers(NA, NB) = 0;
  end
  else
    Result := NA.AsFloat = NB.AsFloat;
end;

function NumberIsNaN(A: TJSONData): Boolean;
var
  N: TJSONNumber;
begin
  Result := False;
  if (A <> nil) and (A.JSONType = jtNumber) then
  begin
    N := TJSONNumber(A);
    if not N.IsInteger then
      Result := N.AsFloat <> N.AsFloat;
  end;
end;

function IsOperatorObject(AObj: TJSONObject): Boolean;
var
  I: Int;
begin
  for I := 0 to AObj.Count - 1 do
    if (Length(AObj.Names[I]) > 0) and (AObj.Names[I][0] = Ord('$')) then
    begin
      Result := True;
      Exit;
    end;
  Result := False;
end;

function IsOperatorDocument(AObj: TJSONObject): Boolean;
begin
  Result := IsOperatorObject(AObj);
end;

function JsonEquals(A, B: TJSONData): Boolean;
var
  I: Int;
  NA, NB: TJSONNumber;
  AA, AB: TJSONArray;
  OA, OB: TJSONObject;
  Child: TJSONData;
begin
  if (A = nil) or (B = nil) then
  begin
    Result := (A = nil) and (B = nil);
    Exit;
  end;

  if A.JSONType <> B.JSONType then
  begin
    Result := False;
    Exit;
  end;

  case A.JSONType of
    jtNull:
      Result := True;
    jtBoolean:
      Result := A.AsBoolean = B.AsBoolean;
    jtString:
      Result := A.AsString = B.AsString;
    jtNumber:
      begin
        NA := TJSONNumber(A);
        NB := TJSONNumber(B);
        Result := NumbersEqual(NA, NB);
      end;
    jtArray:
      begin
        AA := TJSONArray(A);
        AB := TJSONArray(B);
        if AA.Count <> AB.Count then
        begin
          Result := False;
          Exit;
        end;
        for I := 0 to AA.Count - 1 do
          if not JsonEquals(AA[I], AB[I]) then
          begin
            Result := False;
            Exit;
          end;
        Result := True;
      end;
    jtObject:
      begin
        OA := TJSONObject(A);
        OB := TJSONObject(B);
        if OA.Count <> OB.Count then
        begin
          Result := False;
          Exit;
        end;
        for I := 0 to OA.Count - 1 do
        begin
          Child := OB.Find(OA.Names[I]);
          if Child = nil then
          begin
            Result := False;
            Exit;
          end;
          if not JsonEquals(OA.ItemsByIndex[I], Child) then
          begin
            Result := False;
            Exit;
          end;
        end;
        Result := True;
      end;
  else
    Result := False;
  end;
end;

function JSONValuesEqual(A, B: TJSONData): Boolean;
begin
  Result := JsonEquals(A, B);
end;

function IsFilterScalar(AValue: TJSONData): Boolean;
begin
  Result := (AValue <> nil) and
    ((AValue.JSONType = jtNull) or (AValue.JSONType = jtBoolean) or
     (AValue.JSONType = jtNumber) or (AValue.JSONType = jtString));
end;

// Extract the scalar equality operand of a required filter condition.
// Returns False for range, logical, existence and other complex conditions.
function RequiredEqualityOperand(AValue: TJSONData;
  out AOperand: TJSONData): Boolean;
var
  Obj: TJSONObject;
begin
  AOperand := nil;
  if IsFilterScalar(AValue) then
  begin
    AOperand := AValue;
    Result := True;
    Exit;
  end;
  if (AValue <> nil) and (AValue.JSONType = jtObject) and
     IsOperatorDocument(TJSONObject(AValue)) then
  begin
    Obj := TJSONObject(AValue);
    if (Obj.Count = 1) and (Obj.Names[0] = '$eq') and
       IsFilterScalar(Obj.ItemsByIndex[0]) then
    begin
      AOperand := Obj.ItemsByIndex[0];
      Result := True;
      Exit;
    end;
  end;
  Result := False;
end;

function CollectRequiredFilterConditions(AObj: TJSONObject;
  var AConds: TFilterConditionArray): Boolean;
var
  I, J: Int;
  Name: string;
  Value, Operand: TJSONData;
  Arr: TJSONArray;
begin
  Result := True;
  for I := 0 to AObj.Count - 1 do
  begin
    Name := AObj.Names[I];
    Value := AObj.ItemsByIndex[I];
    if Name = '$and' then
    begin
      if not (Value is TJSONArray) then
      begin
        Result := False;
        Exit;
      end;
      Arr := TJSONArray(Value);
      for J := 0 to Arr.Count - 1 do
      begin
        if not (Arr[J] is TJSONObject) then
        begin
          Result := False;
          Exit;
        end;
        if not CollectRequiredFilterConditions(TJSONObject(Arr[J]), AConds) then
          Exit;
      end;
      Continue;
    end;
    if (Length(Name) = 0) or (Name[0] = Ord('$')) then
    begin
      Result := False;
      Exit;
    end;
    if not RequiredEqualityOperand(Value, Operand) then
    begin
      Result := False;
      Exit;
    end;
    SetLength(AConds, Length(AConds) + 1);
    AConds[High(AConds)].Name := Name;
    AConds[High(AConds)].Value := Operand;
  end;
end;

function QueryImpliesFilterCondition(AObj: TJSONObject;
  const AName: string; AValue: TJSONData): Boolean;
var
  I, J, K: Int;
  Name: string;
  Value, Child: TJSONData;
  Arr: TJSONArray;
  OpObj: TJSONObject;
  AllEqual: Boolean;
begin
  Result := False;
  for I := 0 to AObj.Count - 1 do
  begin
    Name := AObj.Names[I];
    Value := AObj.ItemsByIndex[I];
    if Name = '$and' then
    begin
      if Value is TJSONArray then
      begin
        Arr := TJSONArray(Value);
        for J := 0 to Arr.Count - 1 do
          if (Arr[J] is TJSONObject) and
             QueryImpliesFilterCondition(TJSONObject(Arr[J]), AName, AValue) then
          begin
            Result := True;
            Exit;
          end;
      end;
      Continue;
    end;
    if Name <> AName then
      Continue;

    if IsFilterScalar(Value) then
    begin
      if JSONValuesEqual(Value, AValue) then
      begin
        Result := True;
        Exit;
      end;
      Continue;
    end;

    if (Value <> nil) and (Value.JSONType = jtObject) and
       IsOperatorDocument(TJSONObject(Value)) then
    begin
      OpObj := TJSONObject(Value);
      for K := 0 to OpObj.Count - 1 do
      begin
        Child := OpObj.ItemsByIndex[K];
        if OpObj.Names[K] = '$eq' then
        begin
          if IsFilterScalar(Child) and JSONValuesEqual(Child, AValue) then
          begin
            Result := True;
            Exit;
          end;
        end
        else if (OpObj.Names[K] = '$in') and (Child is TJSONArray) then
        begin
          Arr := TJSONArray(Child);
          if Arr.Count > 0 then
          begin
            AllEqual := True;
            for J := 0 to Arr.Count - 1 do
              if not JSONValuesEqual(Arr[J], AValue) then
              begin
                AllEqual := False;
                Break;
              end;
            if AllEqual then
            begin
              Result := True;
              Exit;
            end;
          end;
        end;
      end;
    end;
  end;
end;

function FilterImplies(AQuery, ARequired: TJSONObject): Boolean;
var
  Conds: TFilterConditionArray;
  I: Int;
begin
  if ARequired = nil then
  begin
    Result := True;
    Exit;
  end;
  if AQuery = nil then
  begin
    Result := ARequired.Count = 0;
    Exit;
  end;

  SetLength(Conds, 0);
  if not CollectRequiredFilterConditions(ARequired, Conds) then
  begin
    Result := False;
    Exit;
  end;

  Result := True;
  for I := 0 to High(Conds) do
    if not QueryImpliesFilterCondition(AQuery, Conds[I].Name,
      Conds[I].Value) then
    begin
      Result := False;
      Exit;
    end;
end;

function JsonCompare(A, B: TJSONData; out ACmp: Int): Boolean;
var
  NA, NB: TJSONNumber;
begin
  ACmp := 0;
  if (A = nil) or (B = nil) then
  begin
    Result := False;
    Exit;
  end;

  if A.JSONType <> B.JSONType then
  begin
    Result := False;
    Exit;
  end;

  case A.JSONType of
    jtNumber:
      begin
        // NaN is unordered: no comparison predicate matches it.
        if NumberIsNaN(A) or NumberIsNaN(B) then
        begin
          Result := False;
          Exit;
        end;
        NA := TJSONNumber(A);
        NB := TJSONNumber(B);
        ACmp := CompareNumbers(NA, NB);
        Result := True;
      end;
    jtString:
      begin
        ACmp := CompareStr(A.AsString, B.AsString);
        Result := True;
      end;
    jtBoolean:
      begin
        if A.AsBoolean = B.AsBoolean then ACmp := 0
        else if A.AsBoolean then ACmp := 1
        else ACmp := -1;
        Result := True;
      end;
  else
    Result := False;
  end;
end;

function MatchValueEquals(AField, AOperand: TJSONData): Boolean;
var
  Arr: TJSONArray;
  I: Int;
begin
  if (AField = nil) or (AOperand = nil) then
  begin
    Result := False;
    Exit;
  end;

  if JsonEquals(AField, AOperand) then
  begin
    Result := True;
    Exit;
  end;

  if AField.JSONType = jtArray then
  begin
    Arr := TJSONArray(AField);
    for I := 0 to Arr.Count - 1 do
      if JsonEquals(Arr[I], AOperand) then
      begin
        Result := True;
        Exit;
      end;
  end;

  Result := False;
end;

// AOp: 0 => gt, 1 => gte, 2 => lt, 3 => lte.
function MatchCompare(AField, AOperand: TJSONData; AOp: Int): Boolean;
var
  Arr: TJSONArray;
  I, Cmp: Int;
begin
  if (AField = nil) or (AOperand = nil) then
  begin
    Result := False;
    Exit;
  end;

  if AField.JSONType = jtArray then
  begin
    Arr := TJSONArray(AField);
    for I := 0 to Arr.Count - 1 do
      if MatchCompare(Arr[I], AOperand, AOp) then
      begin
        Result := True;
        Exit;
      end;
    Result := False;
    Exit;
  end;

  if not JsonCompare(AField, AOperand, Cmp) then
  begin
    Result := False;
    Exit;
  end;

  case AOp of
    0: Result := Cmp > 0;
    1: Result := Cmp >= 0;
    2: Result := Cmp < 0;
    3: Result := Cmp <= 0;
  else
    Result := False;
  end;
end;

function MatchIn(AField: TJSONData; AOperand: TJSONData): Boolean;
var
  Arr: TJSONArray;
  I: Int;
begin
  if not (AOperand is TJSONArray) then
    raise ESuzuneError.Create('$in/$nin expects an array');
  if AField = nil then
  begin
    Result := False;
    Exit;
  end;

  Arr := TJSONArray(AOperand);
  for I := 0 to Arr.Count - 1 do
    if MatchValueEquals(AField, Arr[I]) then
    begin
      Result := True;
      Exit;
    end;
  Result := False;
end;

function MatchFieldValue(AValue: TJSONData; AFound: Boolean;
  ACond: TJSONData): Boolean; forward;

function IsLogicalOperatorName(const AName: string): Boolean;
begin
  Result := (AName = '$and') or (AName = '$or') or (AName = '$nor');
end;

// An $elemMatch operand is an operator document when it has only field
// operators. An object with field names (or logical operators) is a filter
// evaluated against object elements.
function IsFieldOperatorDocument(AObj: TJSONObject): Boolean;
var
  I: Int;
  Name: string;
begin
  if AObj.Count = 0 then
  begin
    Result := False;
    Exit;
  end;
  for I := 0 to AObj.Count - 1 do
  begin
    Name := AObj.Names[I];
    if (Length(Name) = 0) or (Name[0] <> Ord('$')) or
       IsLogicalOperatorName(Name) then
    begin
      Result := False;
      Exit;
    end;
  end;
  Result := True;
end;

function MatchElemMatch(AValue: TJSONData; AFound: Boolean;
  AOperand: TJSONData): Boolean;
var
  Arr: TJSONArray;
  I: Int;
  Elem: TJSONData;
  Obj: TJSONObject;
  IsOp: Boolean;
begin
  if not (AOperand is TJSONObject) then
    raise ESuzuneError.Create('$elemMatch expects an object');
  if (not AFound) or (not (AValue is TJSONArray)) then
  begin
    Result := False;
    Exit;
  end;

  Obj := TJSONObject(AOperand);
  if Obj.Count = 0 then
  begin
    // An empty operand matches any element, so any non-empty array matches.
    Result := TJSONArray(AValue).Count > 0;
    Exit;
  end;
  IsOp := IsFieldOperatorDocument(Obj);
  Arr := TJSONArray(AValue);
  for I := 0 to Arr.Count - 1 do
  begin
    Elem := Arr[I];
    if IsOp then
    begin
      if MatchFieldValue(Elem, True, AOperand) then
      begin
        Result := True;
        Exit;
      end;
    end
    else if (Elem is TJSONObject) and
            MatchesFilter(TJSONObject(Elem), Obj) then
    begin
      Result := True;
      Exit;
    end;
  end;
  Result := False;
end;

function MatchAll(AValue: TJSONData; AFound: Boolean;
  AOperand: TJSONData): Boolean;
var
  Arr: TJSONArray;
  I: Int;
  Item, ElemMatch: TJSONData;
begin
  if not (AOperand is TJSONArray) then
    raise ESuzuneError.Create('$all expects an array');
  Arr := TJSONArray(AOperand);
  if Arr.Count = 0 then
  begin
    Result := False;
    Exit;
  end;
  if not AFound then
  begin
    Result := False;
    Exit;
  end;

  for I := 0 to Arr.Count - 1 do
  begin
    Item := Arr[I];
    if Item is TJSONObject then
    begin
      ElemMatch := nil;
      if TJSONObject(Item).Count = 1 then
        ElemMatch := TJSONObject(Item).Find('$elemMatch');
      if ElemMatch <> nil then
      begin
        if not MatchElemMatch(AValue, True, ElemMatch) then
        begin
          Result := False;
          Exit;
        end;
        Continue;
      end;
    end;
    if not MatchValueEquals(AValue, Item) then
    begin
      Result := False;
      Exit;
    end;
  end;
  Result := True;
end;

function ValueMatchesTypeCode(AValue: TJSONData; ACode: Int): Boolean;
begin
  case ACode of
    1: Result := (AValue <> nil) and (AValue is TJSONNumber) and
          (not TJSONNumber(AValue).IsInteger);
    2: Result := (AValue <> nil) and (AValue.JSONType = jtString);
    3: Result := (AValue <> nil) and (AValue.JSONType = jtObject);
    4: Result := (AValue <> nil) and (AValue.JSONType = jtArray);
    8: Result := (AValue <> nil) and (AValue.JSONType = jtBoolean);
    10: Result := (AValue <> nil) and (AValue.JSONType = jtNull);
    16, 18: Result := (AValue <> nil) and (AValue is TJSONNumber) and
      TJSONNumber(AValue).IsInteger;
  else
    raise ESuzuneError.Create('Unsupported $type code: ' + IntToStr(ACode));
  end;
end;

function ValueMatchesTypeName(AValue: TJSONData; const AName: string): Boolean;
var
  T: string;
begin
  T := LowerCase(AName);
  if T = 'number' then
    Result := (AValue <> nil) and (AValue.JSONType = jtNumber)
  else if (T = 'int') or (T = 'integer') or (T = 'long') then
    Result := (AValue <> nil) and (AValue is TJSONNumber) and
      TJSONNumber(AValue).IsInteger
  else if (T = 'double') or (T = 'float') then
    Result := (AValue <> nil) and (AValue is TJSONNumber) and
      (not TJSONNumber(AValue).IsInteger)
  else if T = 'string' then
    Result := (AValue <> nil) and (AValue.JSONType = jtString)
  else if (T = 'bool') or (T = 'boolean') then
    Result := (AValue <> nil) and (AValue.JSONType = jtBoolean)
  else if T = 'null' then
    Result := (AValue <> nil) and (AValue.JSONType = jtNull)
  else if T = 'array' then
    Result := (AValue <> nil) and (AValue.JSONType = jtArray)
  else if T = 'object' then
    Result := (AValue <> nil) and (AValue.JSONType = jtObject)
  else
    raise ESuzuneError.Create('Unsupported $type: ' + AName);
end;

function TypeSpecMatches(AValue: TJSONData; AOperand: TJSONData): Boolean;
var
  Ops: TJSONArray;
  I: Int;
  Item: TJSONData;
  N: TJSONNumber;
begin
  if AOperand is TJSONString then
  begin
    Result := ValueMatchesTypeName(AValue, AOperand.AsString);
    Exit;
  end;
  if AOperand is TJSONNumber then
  begin
    N := TJSONNumber(AOperand);
    if not N.IsInteger then
      raise ESuzuneError.Create('$type expects an integer code');
    Result := ValueMatchesTypeCode(AValue, Int(N.AsInt64));
    Exit;
  end;
  if AOperand is TJSONArray then
  begin
    Ops := TJSONArray(AOperand);
    Result := False;
    for I := 0 to Ops.Count - 1 do
    begin
      Item := Ops[I];
      if (not (Item is TJSONString)) and (not (Item is TJSONNumber)) then
        raise ESuzuneError.Create(
          '$type array elements must be names or codes');
      if TypeSpecMatches(AValue, Item) then
        Result := True;
    end;
    Exit;
  end;
  raise ESuzuneError.Create('$type expects a type name, code, or array');
end;

function FieldMatchesType(AField: TJSONData; AOperand: TJSONData): Boolean;
var
  Arr: TJSONArray;
  I: Int;
begin
  if TypeSpecMatches(AField, AOperand) then
  begin
    Result := True;
    Exit;
  end;
  if AField is TJSONArray then
  begin
    Arr := TJSONArray(AField);
    for I := 0 to Arr.Count - 1 do
      if TypeSpecMatches(Arr[I], AOperand) then
      begin
        Result := True;
        Exit;
      end;
  end;
  Result := False;
end;

function RegexMatchesValue(AValue: TJSONData; ARegex: TRegex): Boolean;
var
  Arr: TJSONArray;
  I: Int;
begin
  if AValue = nil then
  begin
    Result := False;
    Exit;
  end;
  if AValue.JSONType = jtArray then
  begin
    Arr := TJSONArray(AValue);
    for I := 0 to Arr.Count - 1 do
      if RegexMatchesValue(Arr[I], ARegex) then
      begin
        Result := True;
        Exit;
      end;
    Result := False;
    Exit;
  end;
  if AValue.JSONType = jtString then
    Result := ARegex.IsMatch(AValue.AsString)
  else
    Result := False;
end;

function ParseRegexOptions(const AOptions: string): TRegexOptions;
var
  I: Int;
  C: Byte;
  Opts: TRegexOptions;
begin
  Opts := NoOptions();
  for I := 0 to Length(AOptions) - 1 do
  begin
    C := AOptions[I];
    if C = Ord('i') then
      Include(Opts, roIgnoreCase)
    else if C = Ord('m') then
      Include(Opts, roMultiLine)
    else if C = Ord('s') then
      Include(Opts, roDotMatchesNewLine)
    else
      raise ESuzuneError.Create('Unsupported $regex option: ' + Chr(C));
  end;
  Result := Opts;
end;

function MatchRegex(AValue: TJSONData; AFound: Boolean;
  const APattern, AOptions: string): Boolean;
var
  Regex: TRegex;
  Opts: TRegexOptions;
begin
  Opts := ParseRegexOptions(AOptions);
  try
    Regex := TRegex.Create(APattern, Opts);
    Result := AFound and RegexMatchesValue(AValue, Regex);
  except
    on E: ERegexSyntaxError do
      raise ESuzuneError.Create('Invalid $regex pattern: ' + E.Message);
    on E: ERegexComplexity do
      raise ESuzuneError.Create('$regex pattern is too complex');
  end;
end;

function MatchFieldValue(AValue: TJSONData; AFound: Boolean;
  ACond: TJSONData): Boolean;
var
  OpObj: TJSONObject;
  OpName: string;
  Operand: TJSONData;
  I: Int;
  IsOp: Boolean;
  HasRegex, HasOptions: Boolean;
  OptionsData: TJSONData;
  RegexOptions: string;
begin
  IsOp := False;
  if ACond is TJSONObject then
  begin
    OpObj := TJSONObject(ACond);
    IsOp := IsOperatorObject(OpObj);
  end;

  if IsOp then
  begin
    HasRegex := OpObj.Find('$regex') <> nil;
    HasOptions := OpObj.Find('$options') <> nil;
    if HasOptions and not HasRegex then
      raise ESuzuneError.Create('$options requires $regex');
    RegexOptions := '';
    if HasOptions then
    begin
      OptionsData := OpObj.Find('$options');
      if not (OptionsData is TJSONString) then
        raise ESuzuneError.Create('$options expects a string');
      RegexOptions := OptionsData.AsString;
    end;

    for I := 0 to OpObj.Count - 1 do
    begin
      OpName := OpObj.Names[I];
      Operand := OpObj.ItemsByIndex[I];

      if OpName = '$eq' then
      begin
        if not (AFound and MatchValueEquals(AValue, Operand)) then
        begin
          Result := False;
          Exit;
        end;
      end
      else if OpName = '$ne' then
      begin
        if AFound and MatchValueEquals(AValue, Operand) then
        begin
          Result := False;
          Exit;
        end;
      end
      else if OpName = '$gt' then
      begin
        if not (AFound and MatchCompare(AValue, Operand, 0)) then
        begin
          Result := False;
          Exit;
        end;
      end
      else if OpName = '$gte' then
      begin
        if not (AFound and MatchCompare(AValue, Operand, 1)) then
        begin
          Result := False;
          Exit;
        end;
      end
      else if OpName = '$lt' then
      begin
        if not (AFound and MatchCompare(AValue, Operand, 2)) then
        begin
          Result := False;
          Exit;
        end;
      end
      else if OpName = '$lte' then
      begin
        if not (AFound and MatchCompare(AValue, Operand, 3)) then
        begin
          Result := False;
          Exit;
        end;
      end
      else if OpName = '$in' then
      begin
        if not (AFound and MatchIn(AValue, Operand)) then
        begin
          Result := False;
          Exit;
        end;
      end
      else if OpName = '$nin' then
      begin
        if AFound and MatchIn(AValue, Operand) then
        begin
          Result := False;
          Exit;
        end;
      end
      else if OpName = '$exists' then
      begin
        if not (Operand is TJSONBoolean) then
          raise ESuzuneError.Create('$exists expects a boolean');
        if AFound <> Operand.AsBoolean then
        begin
          Result := False;
          Exit;
        end;
      end
      else if OpName = '$not' then
      begin
        if MatchFieldValue(AValue, AFound, Operand) then
        begin
          Result := False;
          Exit;
        end;
      end
      else if OpName = '$size' then
      begin
        if not (Operand is TJSONNumber) then
          raise ESuzuneError.Create('$size expects an integer');
        if not AFound then
        begin
          Result := False;
          Exit;
        end;
        if AValue.JSONType <> jtArray then
        begin
          Result := False;
          Exit;
        end;
        if TJSONArray(AValue).Count <> Operand.AsInt64 then
        begin
          Result := False;
          Exit;
        end;
      end
      else if OpName = '$regex' then
      begin
        if not (Operand is TJSONString) then
          raise ESuzuneError.Create('$regex expects a string');
        if not MatchRegex(AValue, AFound, Operand.AsString, RegexOptions) then
        begin
          Result := False;
          Exit;
        end;
      end
      else if OpName = '$options' then
        Continue
      else if OpName = '$elemMatch' then
      begin
        if not MatchElemMatch(AValue, AFound, Operand) then
        begin
          Result := False;
          Exit;
        end;
      end
      else if OpName = '$all' then
      begin
        if not MatchAll(AValue, AFound, Operand) then
        begin
          Result := False;
          Exit;
        end;
      end
      else if OpName = '$type' then
      begin
        if not FieldMatchesType(AValue, Operand) then
        begin
          Result := False;
          Exit;
        end;
      end
      else
        raise ESuzuneError.Create('Unsupported filter operator: ' + OpName);
    end;
    Result := True;
    Exit;
  end;

  Result := AFound and MatchValueEquals(AValue, ACond);
end;

procedure ValidateFilterFieldCondition(ACond: TJSONData); forward;
procedure ValidateFilterObject(AFilter: TJSONObject); forward;

procedure ValidateFilterElemMatch(AOperand: TJSONData);
var
  Obj: TJSONObject;
begin
  if not (AOperand is TJSONObject) then
    raise ESuzuneError.Create('$elemMatch expects an object');
  Obj := TJSONObject(AOperand);
  if Obj.Count = 0 then
    Exit;
  if IsFieldOperatorDocument(Obj) then
    ValidateFilterFieldCondition(AOperand)
  else
    ValidateFilterObject(Obj);
end;

procedure ValidateFilterAll(AOperand: TJSONData);
var
  Arr: TJSONArray;
  I: Int;
  Item, ElemMatch: TJSONData;
begin
  if not (AOperand is TJSONArray) then
    raise ESuzuneError.Create('$all expects an array');
  Arr := TJSONArray(AOperand);
  for I := 0 to Arr.Count - 1 do
  begin
    Item := Arr[I];
    if Item is TJSONObject then
    begin
      ElemMatch := nil;
      if TJSONObject(Item).Count = 1 then
        ElemMatch := TJSONObject(Item).Find('$elemMatch');
      if ElemMatch <> nil then
        ValidateFilterElemMatch(ElemMatch);
    end;
  end;
end;

procedure ValidateFilterTypeSpec(AOperand: TJSONData);
var
  Arr: TJSONArray;
  N: TJSONNumber;
  I: Int;
begin
  if AOperand is TJSONString then
  begin
    ValueMatchesTypeName(nil, AOperand.AsString);
    Exit;
  end;
  if AOperand is TJSONNumber then
  begin
    N := TJSONNumber(AOperand);
    if not N.IsInteger then
      raise ESuzuneError.Create('$type expects an integer code');
    ValueMatchesTypeCode(nil, Int(N.AsInt64));
    Exit;
  end;
  if AOperand is TJSONArray then
  begin
    Arr := TJSONArray(AOperand);
    for I := 0 to Arr.Count - 1 do
    begin
      if (not (Arr[I] is TJSONString)) and (not (Arr[I] is TJSONNumber)) then
        raise ESuzuneError.Create(
          '$type array elements must be names or codes');
      ValidateFilterTypeSpec(Arr[I]);
    end;
    Exit;
  end;
  raise ESuzuneError.Create('$type expects a type name, code, or array');
end;

procedure ValidateFilterFieldCondition(ACond: TJSONData);
var
  OpObj: TJSONObject;
  OpName: string;
  Operand: TJSONData;
  I: Int;
  HasRegex, HasOptions: Boolean;
  OptionsData: TJSONData;
  RegexOptions: string;
begin
  if not (ACond is TJSONObject) then
    Exit;
  OpObj := TJSONObject(ACond);
  if not IsOperatorDocument(OpObj) then
    Exit;

  HasRegex := OpObj.Find('$regex') <> nil;
  HasOptions := OpObj.Find('$options') <> nil;
  if HasOptions and not HasRegex then
    raise ESuzuneError.Create('$options requires $regex');
  RegexOptions := '';
  if HasOptions then
  begin
    OptionsData := OpObj.Find('$options');
    if not (OptionsData is TJSONString) then
      raise ESuzuneError.Create('$options expects a string');
    RegexOptions := OptionsData.AsString;
    ParseRegexOptions(RegexOptions);
  end;

  for I := 0 to OpObj.Count - 1 do
  begin
    OpName := OpObj.Names[I];
    Operand := OpObj.ItemsByIndex[I];

    if (OpName = '$eq') or (OpName = '$ne') or (OpName = '$gt') or
       (OpName = '$gte') or (OpName = '$lt') or (OpName = '$lte') then
      Continue
    else if (OpName = '$in') or (OpName = '$nin') then
    begin
      if not (Operand is TJSONArray) then
        raise ESuzuneError.Create('$in/$nin expects an array');
    end
    else if OpName = '$exists' then
    begin
      if not (Operand is TJSONBoolean) then
        raise ESuzuneError.Create('$exists expects a boolean');
    end
    else if OpName = '$not' then
      ValidateFilterFieldCondition(Operand)
    else if OpName = '$size' then
    begin
      if not (Operand is TJSONNumber) then
        raise ESuzuneError.Create('$size expects an integer');
    end
    else if OpName = '$regex' then
    begin
      if not (Operand is TJSONString) then
        raise ESuzuneError.Create('$regex expects a string');
      MatchRegex(nil, False, Operand.AsString, RegexOptions);
    end
    else if OpName = '$options' then
      Continue
    else if OpName = '$elemMatch' then
      ValidateFilterElemMatch(Operand)
    else if OpName = '$all' then
      ValidateFilterAll(Operand)
    else if OpName = '$type' then
      ValidateFilterTypeSpec(Operand)
    else
      raise ESuzuneError.Create('Unsupported filter operator: ' + OpName);
  end;
end;

procedure ValidateFilterObject(AFilter: TJSONObject);
var
  I, J: Int;
  Name: string;
  Cond: TJSONData;
  Arr: TJSONArray;
begin
  for I := 0 to AFilter.Count - 1 do
  begin
    Name := AFilter.Names[I];
    Cond := AFilter.ItemsByIndex[I];

    if (Name = '$and') or (Name = '$or') or (Name = '$nor') then
    begin
      if not (Cond is TJSONArray) then
        raise ESuzuneError.Create(Name + ' expects an array');
      Arr := TJSONArray(Cond);
      for J := 0 to Arr.Count - 1 do
      begin
        if not (Arr[J] is TJSONObject) then
          raise ESuzuneError.Create(Name + ' elements must be objects');
        ValidateFilterObject(TJSONObject(Arr[J]));
      end;
      Continue;
    end;
    if (Length(Name) > 0) and (Name[0] = Ord('$')) then
      raise ESuzuneError.Create('Unsupported logical operator: ' + Name);
    ValidateFilterFieldCondition(Cond);
  end;
end;

procedure ValidateFilter(AFilter: TJSONObject);
begin
  if AFilter <> nil then
    ValidateFilterObject(AFilter);
end;

function MatchesFilter(ADoc: TJSONObject; AFilter: TJSONObject): Boolean;
var
  I, J: Int;
  Name: string;
  Cond, Value: TJSONData;
  Arr: TJSONArray;
  Sub: TJSONObject;
  Matched: Boolean;
begin
  for I := 0 to AFilter.Count - 1 do
  begin
    Name := AFilter.Names[I];
    Cond := AFilter.ItemsByIndex[I];

    if Name = '$and' then
    begin
      if not (Cond is TJSONArray) then
        raise ESuzuneError.Create('$and expects an array');
      Arr := TJSONArray(Cond);
      for J := 0 to Arr.Count - 1 do
      begin
        if not (Arr[J] is TJSONObject) then
          raise ESuzuneError.Create('$and elements must be objects');
        Sub := TJSONObject(Arr[J]);
        if not MatchesFilter(ADoc, Sub) then
        begin
          Result := False;
          Exit;
        end;
      end;
    end
    else if Name = '$or' then
    begin
      if not (Cond is TJSONArray) then
        raise ESuzuneError.Create('$or expects an array');
      Arr := TJSONArray(Cond);
      Matched := False;
      if Arr.Count = 0 then
      begin
        Result := False;
        Exit;
      end;
      for J := 0 to Arr.Count - 1 do
      begin
        if not (Arr[J] is TJSONObject) then
          raise ESuzuneError.Create('$or elements must be objects');
        Sub := TJSONObject(Arr[J]);
        if MatchesFilter(ADoc, Sub) then
        begin
          Matched := True;
          Break;
        end;
      end;
      if not Matched then
      begin
        Result := False;
        Exit;
      end;
    end
    else if Name = '$nor' then
    begin
      if not (Cond is TJSONArray) then
        raise ESuzuneError.Create('$nor expects an array');
      Arr := TJSONArray(Cond);
      for J := 0 to Arr.Count - 1 do
      begin
        if not (Arr[J] is TJSONObject) then
          raise ESuzuneError.Create('$nor elements must be objects');
        Sub := TJSONObject(Arr[J]);
        if MatchesFilter(ADoc, Sub) then
        begin
          Result := False;
          Exit;
        end;
      end;
    end
    else if (Length(Name) > 0) and (Name[0] = Ord('$')) then
      raise ESuzuneError.Create('Unsupported logical operator: ' + Name)
    else
    begin
      Value := ADoc.FindPath(Name);
      if not MatchFieldValue(Value, Value <> nil, Cond) then
      begin
        Result := False;
        Exit;
      end;
    end;
  end;

  Result := True;
end;

function ParseFilter(const AJSON: string): TJSONObject;
var
  Parsed: TJSONData;
  Text: string;
begin
  Text := Trim(AJSON);
  if Text = '' then
    Text := '{}';
  Parsed := GetJSON(Text);
  if not (Parsed is TJSONObject) then
    raise ESuzuneError.Create('Filter must be a JSON object');
  Result := TJSONObject(Parsed);
end;

function MatchesFilterJSON(const ADocJSON, AFilterJSON: string): Boolean;
var
  DocData: TJSONData;
  Filter: TJSONObject;
begin
  DocData := GetJSON(ADocJSON);
  if not (DocData is TJSONObject) then
    raise ESuzuneError.Create('Document must be a JSON object');
  Filter := ParseFilter(AFilterJSON);
  Result := MatchesFilter(TJSONObject(DocData), Filter);
end;

function JsonTypeRank(A: TJSONData): Int;
begin
  if A = nil then
  begin
    Result := 0;
    Exit;
  end;
  case A.JSONType of
    jtNull: Result := 0;
    jtNumber: Result := 1;
    jtString: Result := 2;
    jtObject: Result := 3;
    jtArray: Result := 4;
    jtBoolean: Result := 5;
  else
    Result := 6;
  end;
end;

function CompareJSONValues(A, B: TJSONData): Int;
var
  RA, RB, I, N, Cmp: Int;
  AA, AB: TJSONArray;
  ANaN, BNaN: Boolean;
begin
  RA := JsonTypeRank(A);
  RB := JsonTypeRank(B);
  if RA <> RB then
  begin
    if RA < RB then
      Result := -1
    else
      Result := 1;
    Exit;
  end;

  if RA = 0 then
  begin
    Result := 0;
    Exit;
  end;

  // NaN has no place in the numeric order; sort it after all numbers so
  // ordering is deterministic. (Filter comparisons still never match it.)
  if RA = 1 then
  begin
    ANaN := NumberIsNaN(A);
    BNaN := NumberIsNaN(B);
    if ANaN or BNaN then
    begin
      if ANaN and BNaN then
        Result := 0
      else if ANaN then
        Result := 1
      else
        Result := -1;
      Exit;
    end;
  end;

  if (A <> nil) and (B <> nil) then
  begin
    if JsonCompare(A, B, Cmp) then
    begin
      Result := Cmp;
      Exit;
    end;
  end;

  if RA = 4 then
  begin
    AA := TJSONArray(A);
    AB := TJSONArray(B);
    N := AA.Count;
    if AB.Count < N then
      N := AB.Count;
    for I := 0 to N - 1 do
    begin
      Cmp := CompareJSONValues(AA[I], AB[I]);
      if Cmp <> 0 then
      begin
        Result := Cmp;
        Exit;
      end;
    end;
    if AA.Count < AB.Count then
      Result := -1
    else if AA.Count > AB.Count then
      Result := 1
    else
      Result := 0;
    Exit;
  end;

  if RA = 3 then
  begin
    Result := CompareStr(A.AsJSON(), B.AsJSON());
    Exit;
  end;

  Result := 0;
end;

end.
