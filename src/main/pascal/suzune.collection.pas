unit Suzune.Collection;

// Suzune.Collection
// =================
// MongoDB-style document collections over the SuzuDB B+tree.
//
// A collection stores JSON documents. Each document has an _id (string or
// integer). The B+tree key is a type-prefixed encoding of _id:
//
//   string _id:    's' + UTF-8 bytes
//   integer _id:   'n' + 8-byte sortable integer
//
// Documents without an _id are assigned an increasing integer _id. The
// reserved empty key stores the next integer id, so it never collides with
// a document key.
//
// Queries use the filter language in Suzune.Filter. Updates use MongoDB-style
// update operators:
//
//   $set   set a field (or nested path) to a JSON value
//   $unset remove a field
//   $inc   add a number to a numeric field
//   $push  append a value to an array field
//
// Dotted paths are supported for update operators by traversing/creating
// nested objects. Updating _id is rejected. Find returns a materialized
// cursor of matching documents as compact JSON strings.
//
// The cursor is chainable before reading:
//
//   Cursor := Col.Find('{"age":{"$gte":30}}')
//     .Sort('{"age":-1}')
//     .Project('{"name":1,"age":1}')
//     .Skip(10)
//     .Limit(5);
//
// Sort takes {field: 1|-1, ...}; Project uses MongoDB include/exclude rules
// (1 = include, 0 = exclude, with _id as the usual exception); Skip and
// Limit apply after sorting.
//
// Projection paths are dotted object member names. In include mode a path
// that reaches an array walks the array: object elements are kept (as empty
// objects when none of their projected fields exist), scalar elements are
// dropped, and an empty array stays as an empty array. In exclude mode the
// path is removed from each object element and scalar elements are left
// unchanged. Bracket array indices are not supported in projection paths.
// Included fields are emitted in projection order with _id first; _id is
// included by default and can be suppressed with _id: 0.
//
// Secondary indexes can be declared with CreateIndex, CreateUniqueIndex or
// CreateCompositeIndex (options [ioUnique], [ioSparse]) and removed with
// DropIndex (which frees the index pages). They are maintained
// transactionally on insert/update/delete and used automatically for
// equality, $eq, $in, range and $exists:false conditions on a leading index
// prefix, and for $or branches. Composite indexes concatenate their field
// encodings, so a query can use an equality prefix, optionally followed by a
// range on the final field. Unique indexes reject duplicates before any
// writes; UpdateMany validates the whole batch so values can shift through
// each other. A sparse index omits documents missing any indexed field, so
// multiple such documents are allowed in a sparse unique index; a composite
// sparse index is only used when every indexed field is constrained.
//
// Partial indexes (CreatePartialIndex, CreatePartialUniqueIndex,
// CreateCompositePartialIndex, CreateCompositePartialUniqueIndex) include
// only documents matching a filter JSON. For a partial unique index,
// uniqueness applies only among included documents; inserts, updates that
// enter or leave the filter, deletes and rebuilds all respect the filter.
// The planner uses a partial index only when the query structurally implies
// the filter (see FilterImplies); otherwise the query scans.
//
// New indexes use the current exact numeric key encoding. Index definitions
// store their encoding version, so indexes created by older versions (which
// encoded numbers as Float64 alone) stay readable and maintained. RebuildIndex
// rebuilds one index from the current documents, upgrading it to the current
// encoding and freeing its old tree; RebuildIndexes rebuilds every index and
// returns the count. A rebuild is transactional: readers on earlier snapshots
// keep using the old tree until the write transaction commits, and a failed
// rebuild (for example a unique-key violation) leaves the old index intact.
// Both methods require a writable transaction. If writing a replacement
// catalog definition fails, the method attempts to restore the previous
// definitions and frees the new trees only when that restore succeeds;
// otherwise the transaction must be rolled back.
//
// BeginOnlineRebuild/AdvanceOnlineRebuild/AbortOnlineRebuild are low-level
// primitives that operate inside the current write transaction: a shadow tree
// is maintained alongside the old tree while writes continue, each Advance
// scans one batch, and the shadow root is swapped in at the end. See
// Suzune.Rebuild for transaction-owning wrappers and the background job API.
//
// Aggregation pipelines
// ---------------------
// Aggregate(PipelineJSON) runs a JSON array of stages over the collection
// and returns the result documents in a cursor. The supported stages are:
//
//   $match      filter document (same filter language as Find)
//   $project    inclusion, exclusion and computed fields
//   $addFields  add or replace fields (also spelled $set)
//   $unset      remove one or more field paths
//   $sort       {field: 1|-1, ...}
//   $skip       non-negative integer
//   $limit      positive integer
//   $unwind     array field path, or {path, preserveNullAndEmptyArrays,
//               includeArrayIndex}
//   $group      {_id: expression, <field>: {<accumulator>: expression}}
//   $count      output field name; emits one document when input is non-empty
//
// A leading $match uses the normal index planner (and sets LastIndexUsed);
// later stages run in memory. Pipeline order is preserved, except that
// $group output is sorted ascending by its _id value for deterministic
// results.
//
// $project follows MongoDB flag rules: 1, true and non-zero numbers include
// a field; 0 and false exclude it; any other value is an expression.
// Objects without '$' keys are nested projection specifications, while
// operator objects (and $literal) are expressions. Exclusion of a field
// other than _id cannot be mixed with inclusion, computed fields or _id:1.
// _id is included by default and can be suppressed with _id: 0/false. Missing
// or $$REMOVE expression results omit the field.
//
// $unwind drops documents whose path is missing, null or an empty array
// unless preserveNullAndEmptyArrays is true. A non-array scalar produces one
// document unchanged. When includeArrayIndex is used, array elements get
// their 0-based index and non-array or preserved missing/null/empty values
// get a null index. $group requires _id and
// supports the accumulators $sum, $avg, $min, $max, $first, $last, $push,
// $addToSet and $count. $sum and $avg ignore missing and non-numeric values;
// $min and $max ignore missing/null; $push and $addToSet skip missing values
// (explicit nulls are kept); $first and $last yield null for missing.
//
// The expression subset usable in $project, $addFields and $group is: field
// paths ("$a.b"), "$$ROOT"/"$$CURRENT", "$$REMOVE", JSON literals,
// arrays/objects, $literal, $ifNull, $cond, $eq, $ne, $gt, $gte, $lt, $lte,
// $and, $or, $not, $add, $subtract, $multiply, $divide, $concat, $size and
// $arrayElemAt.
//
// Limitations: no $lookup, $facet, $bucket, $out/$merge or $map/$filter/
// $reduce, and no date/string operators beyond $concat. Pipelines are
// evaluated in memory. $unwind paths and computed output paths traverse
// objects only (not arrays). Field paths inside array elements require
// $unwind first.

interface

uses
  SysUtils, Classes, Generics.Collections, Json.Types, Json.Reader,
  Suzune.Errors, Suzune.Types, Suzune.Database, Suzune.BTree, Suzune.Catalog,
  Suzune.Filter, Suzune.Keys, Suzune.Index;

type
  TProjectionMode = (pmNone, pmInclude, pmExclude);
  TIndexOption = (ioUnique, ioSparse);
  TIndexOptions = set of TIndexOption;

  TSuzuneDocumentCursor = class
  private
    FItems: TStringList;
    // Parsed objects parallel to FItems; entries are lazy (nil until needed).
    FObjects: TList<TJSONObject>;
    FPosition: Int;
    FSkip: Int;
    FLimit: Int;
    FProjection: TJSONObject;
    FProjectionMode: TProjectionMode;
    FProjectionIdInclude: Boolean;
    function EffectiveCount(): Int;
    function EffectiveItem(AIndex: Int): string;
    function GetObject(AIndex: Int): TJSONObject;
    // Internal: add a document whose parsed form is already available. The
    // collection layer uses this to avoid parsing a document again for
    // sorting or projection.
    procedure AddDoc(const ADocJSON: string; ADoc: TJSONObject);
  public
    constructor Create();
    procedure Add(const ADocJSON: string);
    function Next(out ADocJSON: string): Boolean;
    procedure Reset();
    function Count(): Int;
    function Item(AIndex: Int): string;

    // Chainable query options. Each returns Self. Call before reading.
    function Sort(const ASortJSON: string): TSuzuneDocumentCursor;
    function Project(const AProjectionJSON: string): TSuzuneDocumentCursor;
    function Skip(AValue: Int): TSuzuneDocumentCursor;
    function Limit(AValue: Int): TSuzuneDocumentCursor;
  end;

  TSuzuneCollection = class
  private
    FTx: TSuzuneTransaction;
    FCatalog: TSuzuneCatalog;
    FDef: TTableDef;
    FTree: TSuzuneBTree;
    FIndexDefs: TIndexDefArray;
    FIndexFilters: array of TJSONObject;
    FLastIndexUsed: string;

    procedure SyncRoot();
    function NextId(): Int64;
    procedure SetNextId(AValue: Int64);
    function EncodeStringKey(const AValue: string): string;
    function EncodeIntKey(AValue: Int64): string;
    function EncodeIdKey(AId: TJSONData): string;
    function TryExactIdKey(AFilter: TJSONObject; out AKey: string): Boolean;
    procedure CollectMatchingDocs(AFilter: TJSONObject; ALimit: Int;
      const AWantRaw, AWantObjects: Boolean;
      AKeys, ARaws: TStringList; AObjects: TList<TJSONObject>);
    procedure ApplyUpdate(ADoc: TJSONObject; AUpdate: TJSONObject);

    procedure SyncIndexRoots(AIndex: Int; AOldTree, AShadowTree: TSuzuneBTree);
    procedure ApplyKeyDiff(ATree: TSuzuneBTree; const ADocKey: string;
      AOldKeys, ANewKeys: TStringList);
    procedure AddPosting(ATree: TSuzuneBTree; const AValueKey,
      ADocKey: string);
    procedure RemovePosting(ATree: TSuzuneBTree; const AValueKey,
      ADocKey: string);
    procedure IndexInsertDoc(const ADocKey: string; ADoc: TJSONObject);
    procedure IndexDeleteDoc(const ADocKey: string; ADoc: TJSONObject);
    procedure IndexUpdateDoc(const ADocKey: string; AOldDoc,
      ANewDoc: TJSONObject);
    function CollectFilterCandidates(AFilter: TJSONObject;
      AUsedIndexes: TStringList): TStringList;
    function CollectIndexCandidates(AFilter: TJSONObject): TStringList;
    procedure ValidateIndexBatch(AKeys: TStringList;
      ANewDocs: TList<TJSONObject>);
    function BuildIndex(const AName: string;
      const AFields: array of string; AOptions: TIndexOptions;
      const AFilterJSON: string): TIndexDef;
    function BuildIndexTree(const AName: string;
      const AFields: array of string; AUnique, ASparse: Boolean;
      AFilter: TJSONObject; AEncodingVersion: Int): TSuzuneBTree;
    function FindIndexDef(const AName: string): Int;
    procedure ClearRebuildStateAndCatalog(AIndex: Int);
    procedure FreeRebuildTree(const ADef: TIndexDef);
    procedure ValidateUniquePostings(ATree: TSuzuneBTree;
      ANewKeys, AUpdated: TDictionary<string, Boolean>;
      const AIndexName: string);
  public
    constructor Create(ATx: TSuzuneTransaction; ACatalog: TSuzuneCatalog;
      const ADef: TTableDef);
    function Definition(): TTableDef;

    // Insert a JSON object. Returns the stored document JSON, including any
    // generated _id. Raises on a duplicate or unsupported _id.
    function InsertOne(const ADocJSON: string): string;

    // Find matching documents in B+tree (_id) order.
    function Find(const AFilterJSON: string): TSuzuneDocumentCursor;
    function FindOne(const AFilterJSON: string; out ADocJSON: string): Boolean;
    function Count(const AFilterJSON: string): Int;

    // Run a JSON aggregation pipeline (an array of stage objects) over the
    // collection and return the resulting documents in a cursor.
    //
    // Supported stages: $match, $project, $addFields/$set, $unset, $sort,
    // $skip, $limit, $unwind, $group and $count. See the unit header for the
    // supported expression and accumulator subset.
    function Aggregate(const APipelineJSON: string): TSuzuneDocumentCursor;

    // Apply an update document to the first/all matches. Returns True if a
    // document was updated, or the number of documents updated.
    function UpdateOne(const AFilterJSON, AUpdateJSON: string): Boolean;
    function UpdateMany(const AFilterJSON, AUpdateJSON: string): Int;

    function DeleteOne(const AFilterJSON: string): Boolean;
    function DeleteMany(const AFilterJSON: string): Int;

    // Create a named secondary index and populate it from existing
    // documents. The index is maintained from then on.
    function CreateIndex(const AName, AFieldPath: string;
      AOptions: TIndexOptions = []): TIndexDef;
    function CreateUniqueIndex(const AName, AFieldPath: string;
      AOptions: TIndexOptions = []): TIndexDef;
    function CreateCompositeIndex(const AName: string;
      const AFields: array of string;
      AOptions: TIndexOptions = []): TIndexDef;
    // Partial indexes include only documents matching AFilterJSON (a normal
    // SuzuDB filter). For a partial unique index, uniqueness is enforced
    // only among documents in the index.
    function CreatePartialIndex(const AName, AFieldPath,
      AFilterJSON: string): TIndexDef;
    function CreatePartialUniqueIndex(const AName, AFieldPath,
      AFilterJSON: string): TIndexDef;
    function CreateCompositePartialIndex(const AName: string;
      const AFields: array of string; const AFilterJSON: string): TIndexDef;
    function CreateCompositePartialUniqueIndex(const AName: string;
      const AFields: array of string; const AFilterJSON: string): TIndexDef;
    function DropIndex(const AName: string): Boolean;
    // Rebuild one index from the collection's current documents, using the
    // current key encoding. Returns False when no such index exists. Raises
    // on failure (for example a unique-key violation) without changing the
    // old index. Requires a writable transaction.
    function RebuildIndex(const AName: string): Boolean;
    // Rebuild every index; returns the number rebuilt. All new trees are
    // built before any catalog definition is replaced, so a build failure
    // leaves every index unchanged.
    function RebuildIndexes(): Int;
    // Low-level online rebuild primitives that operate inside the current
    // write transaction. BeginOnlineRebuild registers a shadow tree and lets
    // concurrent writers maintain both trees; AdvanceOnlineRebuild scans one
    // batch and swaps the shadow in when the scan reaches the end. If a scan
    // batch fails, the rebuild state is cleared and the old index stays
    // usable. Each Begin allocates a token; Advance and Abort take an optional
    // expected token so a driver cannot accidentally advance or abort another
    // attempt. Advance raises ESuzuneStateError when no rebuild is active or
    // the expected token does not match. See Suzune.Rebuild for
    // transaction/background wrappers.
    function BeginOnlineRebuild(const AName: string): Boolean;
    function BeginOnlineRebuildToken(const AName: string;
      out AToken: Int64): Boolean;
    function AdvanceOnlineRebuild(const AName: string; ABatchSize: Int;
      out ADone: Boolean): Int;
    function AdvanceOnlineRebuildToken(const AName: string; ABatchSize: Int;
      AExpectedToken: Int64; out ADone: Boolean): Int;
    procedure AbortOnlineRebuild(const AName: string);
    procedure AbortOnlineRebuildToken(const AName: string;
      AExpectedToken: Int64);
    function IndexDefinitions(): TIndexDefArray;
    // Comma-separated names of indexes used by the most recent query, sorted,
    // or '' if the query scanned the collection.
    function LastIndexUsed(): string;
  end;

// Validate an update document without applying it: update operators, their
// object operands, field paths, _id restrictions and numeric $inc operands.
// Raises ESuzuneError for an invalid update. Useful to reject a malformed
// update even when no document matches.
procedure ValidateUpdate(const AUpdate: TJSONObject);

// Validate a sort specification JSON object. Raises ESuzuneError for a
// malformed specification.
procedure ValidateSortJSON(const ASortJSON: string);

// Validate an aggregation pipeline JSON array without running it against a
// collection. Each stage is checked for shape, operator names and operands.
procedure ValidatePipeline(const APipelineJSON: string);

implementation

type
  TSortField = record
    Path: string;
    Descending: Boolean;
  end;

  TSortFieldArray = array of TSortField;

const
  ConditionEq = 1;
  ConditionIn = 2;
  ConditionRange = 3;
  ConditionExists = 4;
  RangeOpGt = 2;
  RangeOpGte = 3;
  RangeOpLt = 4;
  RangeOpLte = 5;
  IndexPlanExact = 0;
  IndexPlanPrefix = 1;
  IndexPlanRange = 2;
  MaxIndexPlanPrefixes = 256;

type
  TFieldCondition = record
    Kind: Int;
    Operand: TJSONData;
    Values: TJSONArray;
    RangeOp: Int;
  end;

{ Forward declarations for helpers implemented after the cursor. }
function CloneJSON(AData: TJSONData): TJSONData; forward;
procedure SetPath(ADoc: TJSONObject; const APath: string; AValue: TJSONData); forward;
procedure UnsetPath(ADoc: TJSONObject; const APath: string); forward;
function ApplyProjection(ADoc: TJSONObject; AProj: TJSONObject;
  AMode: TProjectionMode; AIdInclude: Boolean): TJSONObject; forward;

// Parse an index filter. An empty filter means a full index and returns nil.
function ParseIndexFilter(const AFilterJSON: string): TJSONObject;
begin
  if Trim(AFilterJSON) = '' then
  begin
    Result := nil;
    Exit;
  end;
  Result := ParseFilter(AFilterJSON);
  ValidateFilter(Result);
end;

function DocMatchesIndexFilter(ADoc: TJSONObject;
  AFilter: TJSONObject): Boolean;
begin
  if AFilter = nil then
    Result := True
  else
    Result := MatchesFilter(ADoc, AFilter);
end;

// Encode a document's keys for one index (empty when the document does not
// belong to a partial index).
function EncodeFilteredIndexKeys(ADoc: TJSONObject; AFilter: TJSONObject;
  const AFields: array of string; ASparse: Boolean;
  AEncodingVersion: Int): TStringList;
begin
  if not DocMatchesIndexFilter(ADoc, AFilter) then
  begin
    Result := TStringList.Create();
    Exit;
  end;
  Result := EncodeCompositeIndexKeys(ADoc, AFields, ASparse,
    AEncodingVersion);
end;

function ParseSortSpec(const ASortJSON: string): TSortFieldArray;
var
  Parsed: TJSONData;
  Obj: TJSONObject;
  V: TJSONData;
  N: TJSONNumber;
  I: Int;
  F: TSortField;
begin
  SetLength(Result, 0);
  if Trim(ASortJSON) = '' then Exit;
  Parsed := GetJSON(ASortJSON);
  if not (Parsed is TJSONObject) then
    raise ESuzuneError.Create('Sort specification must be a JSON object');
  Obj := TJSONObject(Parsed);
  SetLength(Result, Obj.Count);
  for I := 0 to Obj.Count - 1 do
  begin
    F.Path := Obj.Names[I];
    if Length(F.Path) = 0 then
      raise ESuzuneError.Create('Sort field name must not be empty');
    V := Obj.ItemsByIndex[I];
    if not (V is TJSONNumber) then
      raise ESuzuneError.Create('Sort order must be 1 or -1');
    N := TJSONNumber(V);
    if not N.IsInteger then
      raise ESuzuneError.Create('Sort order must be 1 or -1');
    if N.AsInt64 = 1 then
      F.Descending := False
    else if N.AsInt64 = -1 then
      F.Descending := True
    else
      raise ESuzuneError.Create('Sort order must be 1 or -1');
    Result[I] := F;
  end;
end;

function CompareSortDocs(A, B: TJSONObject;
  const AFields: TSortFieldArray): Int32;
var
  I, Cmp: Int;
  VA, VB: TJSONData;
begin
  for I := 0 to High(AFields) do
  begin
    VA := A.FindPath(AFields[I].Path);
    VB := B.FindPath(AFields[I].Path);
    Cmp := CompareJSONValues(VA, VB);
    if AFields[I].Descending then
      Cmp := -Cmp;
    if Cmp <> 0 then
    begin
      Result := Int32(Cmp);
      Exit;
    end;
  end;
  Result := 0;
end;

procedure ResolveProjectionSpec(AProj: TJSONObject;
  out AMode: TProjectionMode; out AIdInclude: Boolean);
var
  I: Int;
  Name: string;
  V: TJSONData;
  N: TJSONNumber;
  IdSpecified, IdInclude: Boolean;
  NonIdInclude, NonIdExclude: Boolean;
  IsOne: Boolean;
begin
  IdSpecified := False;
  IdInclude := False;
  NonIdInclude := False;
  NonIdExclude := False;

  for I := 0 to AProj.Count - 1 do
  begin
    Name := AProj.Names[I];
    V := AProj.ItemsByIndex[I];
    if not (V is TJSONNumber) then
      raise ESuzuneError.Create('Projection values must be 1 or 0');
    N := TJSONNumber(V);
    if not N.IsInteger then
      raise ESuzuneError.Create('Projection values must be 1 or 0');
    if N.AsInt64 = 1 then
      IsOne := True
    else if N.AsInt64 = 0 then
      IsOne := False
    else
      raise ESuzuneError.Create('Projection values must be 1 or 0');

    if Name = '_id' then
    begin
      IdSpecified := True;
      IdInclude := IsOne;
    end
    else if IsOne then
      NonIdInclude := True
    else
      NonIdExclude := True;
  end;

  if NonIdInclude and NonIdExclude then
    raise ESuzuneError.Create(
      'Projection cannot mix include and exclude fields');

  if NonIdInclude then
    AMode := pmInclude
  else if NonIdExclude then
    AMode := pmExclude
  else if IdSpecified then
  begin
    if IdInclude then
      AMode := pmInclude
    else
      AMode := pmExclude;
  end
  else
    AMode := pmNone;

  if AMode = pmNone then
    AIdInclude := True
  else if IdSpecified then
    AIdInclude := IdInclude
  else
    AIdInclude := True;
end;

{ ---- cursor --------------------------------------------------------------- }

constructor TSuzuneDocumentCursor.Create();
begin
  inherited Create();
  FItems := TStringList.Create();
  FObjects := TList<TJSONObject>.Create();
  FPosition := 0;
  FSkip := 0;
  FLimit := 0;
  FProjection := nil;
  FProjectionMode := pmNone;
  FProjectionIdInclude := True;
end;

procedure TSuzuneDocumentCursor.Add(const ADocJSON: string);
begin
  FItems.Add(ADocJSON);
  FObjects.Add(nil);
end;

procedure TSuzuneDocumentCursor.AddDoc(const ADocJSON: string;
  ADoc: TJSONObject);
begin
  FItems.Add(ADocJSON);
  FObjects.Add(ADoc);
end;

function TSuzuneDocumentCursor.GetObject(AIndex: Int): TJSONObject;
var
  Parsed: TJSONData;
begin
  Result := FObjects[AIndex];
  if Result <> nil then
    Exit;
  Parsed := GetJSON(FItems[AIndex]);
  if not (Parsed is TJSONObject) then
    raise ESuzuneCorruptError.Create('Collection document is not an object');
  Result := TJSONObject(Parsed);
  FObjects[AIndex] := Result;
end;

function TSuzuneDocumentCursor.EffectiveCount(): Int;
var
  Total: Int;
begin
  Total := FItems.Count - FSkip;
  if Total < 0 then
    Total := 0;
  if (FLimit > 0) and (Total > FLimit) then
    Total := FLimit;
  Result := Total;
end;

function TSuzuneDocumentCursor.EffectiveItem(AIndex: Int): string;
var
  Index: Int;
  Projected: TJSONObject;
begin
  Index := FSkip + AIndex;
  if FProjectionMode = pmNone then
  begin
    Result := FItems[Index];
    Exit;
  end;

  Projected := ApplyProjection(GetObject(Index), FProjection,
    FProjectionMode, FProjectionIdInclude);
  Result := Projected.AsJSON();
end;

function TSuzuneDocumentCursor.Next(out ADocJSON: string): Boolean;
begin
  if FPosition >= EffectiveCount() then
  begin
    ADocJSON := '';
    Result := False;
    Exit;
  end;
  ADocJSON := EffectiveItem(FPosition);
  Inc(FPosition);
  Result := True;
end;

procedure TSuzuneDocumentCursor.Reset();
begin
  FPosition := 0;
end;

function TSuzuneDocumentCursor.Count(): Int;
begin
  Result := EffectiveCount();
end;

function TSuzuneDocumentCursor.Item(AIndex: Int): string;
begin
  if (AIndex < 0) or (AIndex >= EffectiveCount()) then
  begin
    Result := '';
    Exit;
  end;
  Result := EffectiveItem(AIndex);
end;

function TSuzuneDocumentCursor.Sort(
  const ASortJSON: string): TSuzuneDocumentCursor;
var
  Fields: TSortFieldArray;
  Docs: TList<TJSONObject>;
  I: Int;
begin
  Fields := ParseSortSpec(ASortJSON);
  if Length(Fields) > 0 then
  begin
    Docs := TList<TJSONObject>.Create();
    for I := 0 to FItems.Count - 1 do
      Docs.Add(GetObject(I));

    Docs.Sort(
      function(A, B: TJSONObject): Int32
      begin
        Result := CompareSortDocs(A, B, Fields);
      end);

    FItems.Clear();
    FObjects.Clear();
    for I := 0 to Docs.Count - 1 do
    begin
      FItems.Add(Docs[I].AsJSON());
      FObjects.Add(Docs[I]);
    end;
    Docs := nil;
  end;
  FPosition := 0;
  Result := Self;
end;

function TSuzuneDocumentCursor.Project(
  const AProjectionJSON: string): TSuzuneDocumentCursor;
var
  Parsed: TJSONData;
  Obj: TJSONObject;
begin
  if Trim(AProjectionJSON) = '' then
  begin
    FProjection := nil;
    FProjectionMode := pmNone;
    FProjectionIdInclude := True;
    FPosition := 0;
    Result := Self;
    Exit;
  end;

  Parsed := GetJSON(AProjectionJSON);
  if not (Parsed is TJSONObject) then
    raise ESuzuneError.Create('Projection must be a JSON object');
  Obj := TJSONObject(Parsed);
  ResolveProjectionSpec(Obj, FProjectionMode, FProjectionIdInclude);
  if FProjectionMode = pmNone then
    FProjection := nil
  else
    FProjection := Obj;
  FPosition := 0;
  Result := Self;
end;

function TSuzuneDocumentCursor.Skip(AValue: Int): TSuzuneDocumentCursor;
begin
  if AValue < 0 then
    FSkip := 0
  else
    FSkip := AValue;
  FPosition := 0;
  Result := Self;
end;

function TSuzuneDocumentCursor.Limit(AValue: Int): TSuzuneDocumentCursor;
begin
  if AValue < 0 then
    FLimit := 0
  else
    FLimit := AValue;
  FPosition := 0;
  Result := Self;
end;

{ ---- small JSON helpers --------------------------------------------------- }

function CloneJSON(AData: TJSONData): TJSONData;
var
  I: Int;
  Arr: TJSONArray;
  Obj: TJSONObject;
begin
  if AData = nil then
  begin
    Result := nil;
    Exit;
  end;

  case AData.JSONType of
    jtNull:
      Result := TJSONNull.Create();
    jtBoolean:
      Result := TJSONBoolean.Create(AData.AsBoolean);
    jtNumber:
      // Preserve the original lexeme (and integer flag) so parsed numbers
      // round-trip exactly, including floats and NaN spellings.
      Result := TJSONNumber.CreateText(AData.AsJSON(),
        TJSONNumber(AData).IsInteger);
    jtString:
      Result := TJSONString.Create(AData.AsString);
    jtArray:
      begin
        Arr := TJSONArray.Create();
        for I := 0 to AData.Count - 1 do
          Arr.Add(CloneJSON(TJSONArray(AData)[I]));
        Result := Arr;
      end;
    jtObject:
      begin
        Obj := TJSONObject.Create();
        for I := 0 to AData.Count - 1 do
          Obj.Add(TJSONObject(AData).Names[I],
            CloneJSON(TJSONObject(AData).ItemsByIndex[I]));
        Result := Obj;
      end;
  else
    raise ESuzuneError.Create('Unsupported JSON value in clone');
  end;
end;

procedure SplitPath(const APath: string; out AParentPath, ALeaf: string);
var
  I: Int;
begin
  I := Length(APath) - 1;
  while I >= 0 do
  begin
    if APath[I] = Ord('.') then
      Break;
    Dec(I);
  end;
  if I < 0 then
  begin
    AParentPath := '';
    ALeaf := APath;
  end
  else
  begin
    AParentPath := Copy(APath, 0, I);
    ALeaf := Copy(APath, I + 1, Length(APath) - I - 1);
  end;
end;

// Walk AParentPath creating missing intermediate objects when ACreate is
// true. Returns False if a segment is missing (or crosses a non-object)
// when ACreate is false.
function GetOrCreateParent(ADoc: TJSONObject; const AParentPath: string;
  ACreate: Boolean; out AParent: TJSONObject): Boolean;
var
  Cur, NextObj: TJSONObject;
  Start, Dot, Len: Int;
  Seg: string;
  NodeData: TJSONData;
begin
  AParent := nil;
  if AParentPath = '' then
  begin
    AParent := ADoc;
    Result := True;
    Exit;
  end;

  Cur := ADoc;
  Start := 0;
  Len := Length(AParentPath);
  while Start < Len do
  begin
    Dot := Start;
    while Dot < Len do
    begin
      if AParentPath[Dot] = Ord('.') then
        Break;
      Inc(Dot);
    end;

    Seg := Copy(AParentPath, Start, Dot - Start);
    if Seg = '' then
      raise ESuzuneError.Create('Invalid field path: ' + AParentPath);

    NodeData := Cur.Find(Seg);
    if NodeData = nil then
    begin
      if not ACreate then
      begin
        Result := False;
        Exit;
      end;
      NextObj := TJSONObject.Create();
      Cur.Add(Seg, NextObj);
      Cur := NextObj;
    end
    else if NodeData is TJSONObject then
      Cur := TJSONObject(NodeData)
    else
    begin
      if not ACreate then
      begin
        Result := False;
        Exit;
      end;
      raise ESuzuneError.Create('Field path crosses a non-object: ' + Seg);
    end;

    if Dot >= Len then
      Start := Len
    else
      Start := Dot + 1;
  end;

  AParent := Cur;
  Result := True;
end;

procedure SetPath(ADoc: TJSONObject; const APath: string; AValue: TJSONData);
var
  ParentPath, Leaf: string;
  Parent: TJSONObject;
begin
  SplitPath(APath, ParentPath, Leaf);
  if Leaf = '' then
    raise ESuzuneError.Create('Invalid field path: ' + APath);
  Parent := nil;
  if not GetOrCreateParent(ADoc, ParentPath, True, Parent) then
    raise ESuzuneError.Create('Cannot resolve field path: ' + APath);
  Parent.Remove(Leaf);
  Parent.Add(Leaf, AValue);
end;

procedure UnsetPath(ADoc: TJSONObject; const APath: string);
var
  ParentPath, Leaf: string;
  Parent: TJSONObject;
begin
  SplitPath(APath, ParentPath, Leaf);
  if Leaf = '' then
    raise ESuzuneError.Create('Invalid field path: ' + APath);
  Parent := nil;
  if GetOrCreateParent(ADoc, ParentPath, False, Parent) then
    Parent.Remove(Leaf);
end;

procedure SplitFirstPath(const APath: string; out AFirst, ARest: string);
var
  I: Int;
begin
  I := 0;
  while (I < Length(APath)) and (APath[I] <> Ord('.')) do
    Inc(I);
  if I >= Length(APath) then
  begin
    AFirst := APath;
    ARest := '';
  end
  else
  begin
    AFirst := Copy(APath, 0, I);
    ARest := Copy(APath, I + 1, Length(APath) - I - 1);
  end;
end;

function ProjectIncludeObject(ASrc: TJSONObject;
  APaths: TStringList): TJSONObject; forward;
function ProjectIncludeArray(ASrc: TJSONArray;
  APaths: TStringList): TJSONArray; forward;

// Apply one inclusion projection path tree to an object. Arrays reached by a
// dotted path are walked element-wise: object elements are kept (possibly as
// empty objects), nested arrays are walked recursively, and scalar elements
// are dropped.
function ProjectIncludeObject(ASrc: TJSONObject;
  APaths: TStringList): TJSONObject;
var
  I, J: Int;
  Seg, First, Rest: string;
  Segs, RestPaths: TStringList;
  Child: TJSONData;
  Exact: Boolean;
begin
  Result := TJSONObject.Create();
  Segs := TStringList.Create();
  for I := 0 to APaths.Count - 1 do
  begin
    SplitFirstPath(APaths[I], First, Rest);
    if (First <> '') and (Segs.IndexOf(First) < 0) then
      Segs.Add(First);
  end;

  for I := 0 to Segs.Count - 1 do
  begin
    Seg := Segs[I];
    Child := ASrc.Find(Seg);
    if Child = nil then
      Continue;

    Exact := False;
    RestPaths := TStringList.Create();
    for J := 0 to APaths.Count - 1 do
    begin
      SplitFirstPath(APaths[J], First, Rest);
      if First <> Seg then
        Continue;
      if Rest = '' then
        Exact := True
      else
        RestPaths.Add(Rest);
    end;

    if Exact then
      Result.Add(Seg, CloneJSON(Child))
    else if Child is TJSONObject then
      Result.Add(Seg, ProjectIncludeObject(TJSONObject(Child), RestPaths))
    else if Child is TJSONArray then
      Result.Add(Seg, ProjectIncludeArray(TJSONArray(Child), RestPaths));
  end;
end;

function ProjectIncludeArray(ASrc: TJSONArray;
  APaths: TStringList): TJSONArray;
var
  I: Int;
  Elem: TJSONData;
begin
  Result := TJSONArray.Create();
  for I := 0 to ASrc.Count - 1 do
  begin
    Elem := ASrc[I];
    if Elem is TJSONObject then
      Result.Add(ProjectIncludeObject(TJSONObject(Elem), APaths))
    else if Elem is TJSONArray then
      Result.Add(ProjectIncludeArray(TJSONArray(Elem), APaths));
  end;
end;

procedure RemoveProjectionPath(AData: TJSONData; const APath: string);
var
  Obj: TJSONObject;
  Arr: TJSONArray;
  Child: TJSONData;
  First, Rest: string;
  I: Int;
begin
  if AData = nil then
    Exit;
  if AData is TJSONArray then
  begin
    Arr := TJSONArray(AData);
    for I := 0 to Arr.Count - 1 do
      RemoveProjectionPath(Arr[I], APath);
    Exit;
  end;
  if not (AData is TJSONObject) then
    Exit;

  Obj := TJSONObject(AData);
  SplitFirstPath(APath, First, Rest);
  if First = '' then
    Exit;
  if Rest = '' then
  begin
    Obj.Remove(First);
    Exit;
  end;
  Child := Obj.Find(First);
  if Child <> nil then
    RemoveProjectionPath(Child, Rest);
end;

function ApplyProjection(ADoc: TJSONObject; AProj: TJSONObject;
  AMode: TProjectionMode; AIdInclude: Boolean): TJSONObject;
var
  ResultDoc: TJSONObject;
  I: Int;
  Name: string;
  V: TJSONData;
  N: TJSONNumber;
  Paths, NonIdPaths: TStringList;
  NestedId: Boolean;
begin
  if AMode = pmInclude then
  begin
    NonIdPaths := TStringList.Create();
    for I := 0 to AProj.Count - 1 do
    begin
      Name := AProj.Names[I];
      if Name = '_id' then Continue;
      V := AProj.ItemsByIndex[I];
      if not (V is TJSONNumber) then Continue;
      N := TJSONNumber(V);
      if N.AsInt64 <> 1 then Continue;
      NonIdPaths.Add(Name);
    end;
    NestedId := False;
    for I := 0 to NonIdPaths.Count - 1 do
      if Copy(NonIdPaths[I], 0, 4) = '_id.' then
        NestedId := True;
    Paths := TStringList.Create();
    if AIdInclude and (not NestedId) then
      Paths.Add('_id');
    for I := 0 to NonIdPaths.Count - 1 do
      Paths.Add(NonIdPaths[I]);
    Result := ProjectIncludeObject(ADoc, Paths);
    Exit;
  end;

  if AMode = pmExclude then
  begin
    ResultDoc := TJSONObject(CloneJSON(ADoc));
    for I := 0 to AProj.Count - 1 do
    begin
      Name := AProj.Names[I];
      V := AProj.ItemsByIndex[I];
      if not (V is TJSONNumber) then Continue;
      N := TJSONNumber(V);
      if N.AsInt64 = 0 then
        RemoveProjectionPath(ResultDoc, Name);
    end;
    if not AIdInclude then
      ResultDoc.Remove('_id');
    Result := ResultDoc;
    Exit;
  end;

  Result := TJSONObject(CloneJSON(ADoc));
end;

procedure IncPath(ADoc: TJSONObject; const APath: string;
  AOperand: TJSONData);
var
  ParentPath, Leaf: string;
  Parent: TJSONObject;
  Existing: TJSONData;
  NOperand, NExisting: TJSONNumber;
  IsFloat: Boolean;
  NewInt: Int64;
  NewFloat: Float64;
begin
  if not (AOperand is TJSONNumber) then
    raise ESuzuneError.Create('$inc expects a number');
  NOperand := TJSONNumber(AOperand);

  SplitPath(APath, ParentPath, Leaf);
  if Leaf = '' then
    raise ESuzuneError.Create('Invalid field path: ' + APath);
  Parent := nil;
  if not GetOrCreateParent(ADoc, ParentPath, True, Parent) then
    raise ESuzuneError.Create('Cannot resolve field path: ' + APath);

  Existing := Parent.Find(Leaf);
  IsFloat := not NOperand.IsInteger;
  NewInt := 0;
  NewFloat := 0;

  if Existing = nil then
  begin
    if IsFloat then
      NewFloat := NOperand.AsFloat
    else
      NewInt := NOperand.AsInt64;
  end
  else
  begin
    if not (Existing is TJSONNumber) then
      raise ESuzuneError.Create('$inc target is not a number');
    NExisting := TJSONNumber(Existing);
    if not NExisting.IsInteger then
      IsFloat := True;

    if IsFloat then
      NewFloat := NExisting.AsFloat + NOperand.AsFloat
    else
      NewInt := NExisting.AsInt64 + NOperand.AsInt64;
  end;

  Parent.Remove(Leaf);
  if IsFloat then
    Parent.Add(Leaf, TJSONNumber.CreateFloat(NewFloat))
  else
    Parent.Add(Leaf, TJSONNumber.CreateInt(NewInt));
end;

procedure PushPath(ADoc: TJSONObject; const APath: string;
  AOperand: TJSONData);
var
  ParentPath, Leaf: string;
  Parent: TJSONObject;
  Existing: TJSONData;
  Arr: TJSONArray;
begin
  SplitPath(APath, ParentPath, Leaf);
  if Leaf = '' then
    raise ESuzuneError.Create('Invalid field path: ' + APath);
  Parent := nil;
  if not GetOrCreateParent(ADoc, ParentPath, True, Parent) then
    raise ESuzuneError.Create('Cannot resolve field path: ' + APath);

  Existing := Parent.Find(Leaf);
  if Existing = nil then
  begin
    Arr := TJSONArray.Create();
    Arr.Add(CloneJSON(AOperand));
    Parent.Add(Leaf, Arr);
  end
  else if Existing is TJSONArray then
    TJSONArray(Existing).Add(CloneJSON(AOperand))
  else
    raise ESuzuneError.Create('$push target is not an array');
end;

{ ---- TSuzuneCollection ---------------------------------------------------- }

constructor TSuzuneCollection.Create(ATx: TSuzuneTransaction;
  ACatalog: TSuzuneCatalog; const ADef: TTableDef);
var
  I: Int;
begin
  inherited Create();
  if ADef.Kind <> skCollection then
    raise ESuzuneError.Create('Schema entry is not a collection');
  FTx := ATx;
  FCatalog := ACatalog;
  FDef := ADef;
  FTree := TSuzuneBTree.Create(FTx, ADef.RootPage);
  FCatalog.GetIndexes(FDef.Name, FIndexDefs);
  SetLength(FIndexFilters, Length(FIndexDefs));
  for I := 0 to High(FIndexDefs) do
    FIndexFilters[I] := ParseIndexFilter(FIndexDefs[I].Filter);
  // Clean up shadow trees left behind by a crashed/previous session. A
  // rebuild from the current session may be active and is left untouched.
  if not FTx.ReadOnly then
    for I := 0 to High(FIndexDefs) do
      if (FIndexDefs[I].RebuildSessionId <> 0) and
         (FIndexDefs[I].RebuildSessionId <> FTx.Database.SessionId) then
      begin
        ClearRebuildStateAndCatalog(I);
      end;
  FLastIndexUsed := '';
end;

function TSuzuneCollection.Definition(): TTableDef;
begin
  Result := FDef;
end;

procedure TSuzuneCollection.SyncRoot();
begin
  if FTree.RootPage() <> FDef.RootPage then
  begin
    FDef.RootPage := FTree.RootPage();
    if FCatalog <> nil then
      FCatalog.UpdateTable(FDef);
  end;
end;

function IsScalarJSON(AValue: TJSONData): Boolean;
begin
  if AValue = nil then
  begin
    Result := False;
    Exit;
  end;
  Result := (AValue.JSONType = jtNull) or (AValue.JSONType = jtBoolean) or
    (AValue.JSONType = jtNumber) or (AValue.JSONType = jtString);
end;

function AllScalarJSON(AArr: TJSONArray): Boolean;
var
  I: Int;
begin
  for I := 0 to AArr.Count - 1 do
    if not IsScalarJSON(AArr[I]) then
    begin
      Result := False;
      Exit;
    end;
  Result := True;
end;

// Search AFilter (top level and $and members) for a usable condition on one
// field. Returns the first indexable condition found.
function FindFieldCondition(AFilter: TJSONObject; const AFieldPath: string;
  out ACond: TFieldCondition): Boolean;
var
  I, J: Int;
  Name: string;
  Cond, OpVal: TJSONData;
  Arr: TJSONArray;
  OpObj: TJSONObject;
  Op: string;
begin
  ACond.Kind := 0;
  ACond.Operand := nil;
  ACond.Values := nil;
  ACond.RangeOp := 0;

  for I := 0 to AFilter.Count - 1 do
  begin
    Name := AFilter.Names[I];
    Cond := AFilter.ItemsByIndex[I];

    if Name = '$and' then
    begin
      if Cond is TJSONArray then
      begin
        Arr := TJSONArray(Cond);
        for J := 0 to Arr.Count - 1 do
          if Arr[J] is TJSONObject then
            if FindFieldCondition(TJSONObject(Arr[J]), AFieldPath, ACond) then
            begin
              Result := True;
              Exit;
            end;
      end;
      Continue;
    end;

    if (Length(Name) > 0) and (Name[0] = Ord('$')) then
      Continue;
    if Name <> AFieldPath then
      Continue;

    if (Cond is TJSONObject) and IsOperatorDocument(TJSONObject(Cond)) then
    begin
      OpObj := TJSONObject(Cond);

      for J := 0 to OpObj.Count - 1 do
        if OpObj.Names[J] = '$eq' then
        begin
          OpVal := OpObj.ItemsByIndex[J];
          if IsScalarJSON(OpVal) then
          begin
            ACond.Kind := ConditionEq;
            ACond.Operand := OpVal;
            Result := True;
            Exit;
          end;
        end;

      for J := 0 to OpObj.Count - 1 do
        if OpObj.Names[J] = '$in' then
        begin
          OpVal := OpObj.ItemsByIndex[J];
          if (OpVal is TJSONArray) and AllScalarJSON(TJSONArray(OpVal)) then
          begin
            ACond.Kind := ConditionIn;
            ACond.Values := TJSONArray(OpVal);
            Result := True;
            Exit;
          end;
        end;

      for J := 0 to OpObj.Count - 1 do
      begin
        Op := OpObj.Names[J];
        OpVal := OpObj.ItemsByIndex[J];
        if not IsScalarJSON(OpVal) then Continue;
        if Op = '$gt' then
          ACond.RangeOp := RangeOpGt
        else if Op = '$gte' then
          ACond.RangeOp := RangeOpGte
        else if Op = '$lt' then
          ACond.RangeOp := RangeOpLt
        else if Op = '$lte' then
          ACond.RangeOp := RangeOpLte
        else
          Continue;
        ACond.Kind := ConditionRange;
        ACond.Operand := OpVal;
        Result := True;
        Exit;
      end;

      for J := 0 to OpObj.Count - 1 do
        if OpObj.Names[J] = '$exists' then
        begin
          OpVal := OpObj.ItemsByIndex[J];
          if OpVal is TJSONBoolean then
          begin
            ACond.Kind := ConditionExists;
            ACond.Operand := OpVal;
            Result := True;
            Exit;
          end;
        end;

      Continue;
    end;

    if IsScalarJSON(Cond) then
    begin
      ACond.Kind := ConditionEq;
      ACond.Operand := Cond;
      Result := True;
      Exit;
    end;
  end;

  Result := False;
end;

function PostingHasOtherDoc(ATree: TSuzuneBTree;
  const AValueKey, ADocKey: string): Boolean;
var
  Raw: string;
  Keys: TStringList;
  I: Int;
begin
  Result := False;
  if not ATree.Get(AValueKey, Raw) then Exit;
  Keys := TStringList.Create();
  DecodePostingList(Raw, Keys);
  for I := 0 to Keys.Count - 1 do
    if Keys[I] <> ADocKey then
    begin
      Result := True;
      Exit;
    end;
end;

// Build an index access plan for ADef. AKind:
//   IndexPlanExact  - APrefixes holds full composite keys to look up directly
//   IndexPlanPrefix - APrefixes holds leading equality prefixes to scan
//   IndexPlanRange  - APrefixes holds leading equality prefixes; ARangeOp and
//                     ARangeKey constrain the final index field
function BuildIndexPlan(AFilter: TJSONObject; const ADef: TIndexDef;
  AIndexFilter: TJSONObject;
  out AKind: Int; out APrefixes: TStringList; out ARangeOp: Int;
  out ARangeKey: string; out AScore: Int): Boolean;
var
  I, J, K, N, EqCount: Int;
  Cond: TFieldCondition;
  Prefixes, NewPrefixes, FieldKeys: TStringList;
  Key, Prefix: string;
  RangeOp: Int;
  RangeKey: string;
  HasRange, EncodeOK, Overflow: Boolean;
begin
  AKind := -1;
  APrefixes := nil;
  ARangeOp := 0;
  ARangeKey := '';
  AScore := 0;
  Result := False;

  try
    N := Length(ADef.Fields);
    if N = 0 then Exit;
    // A partial index may only answer a query that implies its filter.
    if (AIndexFilter <> nil) and not FilterImplies(AFilter, AIndexFilter) then
      Exit;

    Prefixes := TStringList.Create();
    Prefixes.Add('');
    EqCount := 0;
    HasRange := False;
    RangeOp := 0;
    RangeKey := '';

    for I := 0 to N - 1 do
    begin
      FindFieldCondition(AFilter, ADef.Fields[I], Cond);

      if (Cond.Kind = ConditionEq) or (Cond.Kind = ConditionIn) or
         ((not ADef.Sparse) and (Cond.Kind = ConditionExists) and
          (Cond.Operand is TJSONBoolean) and
          (not TJSONBoolean(Cond.Operand).AsBoolean)) then
      begin
        FieldKeys := TStringList.Create();
        EncodeOK := True;
        if Cond.Kind = ConditionEq then
        begin
          if TryEncodeIndexValue(Cond.Operand, Key, ADef.EncodingVersion) then
            FieldKeys.Add(Key)
          else
            EncodeOK := False;
        end
        else if Cond.Kind = ConditionIn then
        begin
          for J := 0 to Cond.Values.Count - 1 do
          begin
            if TryEncodeIndexValue(Cond.Values[J], Key,
                 ADef.EncodingVersion) then
              FieldKeys.Add(Key)
            else
            begin
              EncodeOK := False;
              Break;
            end;
          end;
        end
        else
          // $exists:false is a superset of the missing-key lookup.
          FieldKeys.Add(NullIndexKey());

        if not EncodeOK or (FieldKeys.Count = 0) then
          Break;

        NewPrefixes := TStringList.Create();
        Overflow := False;
        for J := 0 to Prefixes.Count - 1 do
        begin
          Prefix := Prefixes[J];
          for K := 0 to FieldKeys.Count - 1 do
          begin
            if Length(Prefix) + Length(FieldKeys[K]) > IndexMaxKeyLength then
            begin
              Overflow := True;
              Break;
            end;
            NewPrefixes.Add(Prefix + FieldKeys[K]);
            if NewPrefixes.Count > MaxIndexPlanPrefixes then
            begin
              Overflow := True;
              Break;
            end;
          end;
          if Overflow then Break;
        end;

        if Overflow then
        begin
          NewPrefixes := nil;
          Break;
        end;
        Prefixes := NewPrefixes;
        Inc(EqCount);
        Continue;
      end;

      if Cond.Kind = ConditionExists then
        Break;

      if Cond.Kind = ConditionRange then
      begin
        if I = N - 1 then
        begin
          if TryEncodeIndexValue(Cond.Operand, Key,
               ADef.EncodingVersion) then
          begin
            HasRange := True;
            RangeOp := Cond.RangeOp;
            RangeKey := Key;
          end;
        end;
        Break;
      end;

      Break;
    end;

    if (EqCount = N) and not HasRange then
    begin
      AKind := IndexPlanExact;
      APrefixes := Prefixes;
      AScore := 1000 + EqCount * 10;
      Result := True;
    end
    else if HasRange and (EqCount = N - 1) then
    begin
      AKind := IndexPlanRange;
      APrefixes := Prefixes;
      ARangeOp := RangeOp;
      ARangeKey := RangeKey;
      AScore := 500 + EqCount * 10;
      Result := True;
    end
    else if (EqCount > 0) and
            not (ADef.Sparse and (Length(ADef.Fields) > 1)) then
    begin
      AKind := IndexPlanPrefix;
      APrefixes := Prefixes;
      AScore := 100 + EqCount * 10;
      Result := True;
    end;
  except
    on E: ESuzuneError do
    begin
      AKind := -1;
      APrefixes := nil;
      Result := False;
    end;
  end;
end;

function CollectIndexPlanCandidates(ATx: TSuzuneTransaction;
  const ADef: TIndexDef; AKind: Int; APrefixes: TStringList;
  ARangeOp: Int; const ARangeKey: string): TStringList;
var
  Candidates: TStringList;
  Tree: TSuzuneBTree;
  Key, Raw, Prefix, Suffix: string;
  I, P, Tag, QTag, Cmp: Int;
  More: Boolean;
begin
  Candidates := TStringList.Create();
  Candidates.Sorted := True;
  Candidates.Duplicates := dupIgnore;
  Tree := TSuzuneBTree.Create(ATx, ADef.RootPage);

  if AKind = IndexPlanExact then
  begin
    for I := 0 to APrefixes.Count - 1 do
      if Tree.Get(APrefixes[I], Raw) then
        DecodePostingList(Raw, Candidates);
  end
  else
  begin
    QTag := 0;
    if (AKind = IndexPlanRange) and (Length(ARangeKey) > 0) then
      QTag := ARangeKey[0];

    for I := 0 to APrefixes.Count - 1 do
    begin
      Prefix := APrefixes[I];
      if (AKind = IndexPlanRange) and
         ((ARangeOp = RangeOpGt) or (ARangeOp = RangeOpGte)) then
        More := Tree.SeekGE(Prefix + ARangeKey, Key, Raw)
      else if (AKind = IndexPlanRange) and (QTag > 0) then
        // Start at the first entry of the operand's type tag; entries with
        // lower tags cannot compare with the operand and cannot match.
        More := Tree.SeekGE(Prefix + Chr(QTag), Key, Raw)
      else
        More := Tree.SeekGE(Prefix, Key, Raw);

      while More do
      begin
        if (Length(Key) < Length(Prefix)) or
           (Copy(Key, 0, Length(Prefix)) <> Prefix) then
          Break;

        if AKind = IndexPlanPrefix then
          DecodePostingList(Raw, Candidates)
        else
        begin
          P := Length(Prefix);
          Suffix := Copy(Key, P, Length(Key) - P);
          if Length(Suffix) > 0 then
          begin
            Tag := Suffix[0];
            if Tag > QTag then
              Break;
            if Tag = QTag then
            begin
              Cmp := CompareBinary(Suffix, ARangeKey);
              // Include the boundary posting for strict comparisons too.
              // That keeps legacy Float64-encoded indexes correct and is
              // harmless for exact-encoded indexes; full filter verification
              // removes values that do not satisfy the comparison.
              if ((ARangeOp = RangeOpGt) and (Cmp >= 0)) or
                 ((ARangeOp = RangeOpGte) and (Cmp >= 0)) or
                 ((ARangeOp = RangeOpLt) and (Cmp <= 0)) or
                 ((ARangeOp = RangeOpLte) and (Cmp <= 0)) then
                DecodePostingList(Raw, Candidates);
              if ((ARangeOp = RangeOpLt) or (ARangeOp = RangeOpLte)) and
                 (Cmp > 0) then
                Break;
            end;
          end;
        end;
        More := Tree.Next(Key, Raw);
      end;
    end;
  end;

  Result := Candidates;
end;

procedure TSuzuneCollection.SyncIndexRoots(AIndex: Int;
  AOldTree, AShadowTree: TSuzuneBTree);
var
  Changed: Boolean;
begin
  Changed := False;
  if AOldTree <> nil then
    if AOldTree.RootPage() <> FIndexDefs[AIndex].RootPage then
    begin
      FIndexDefs[AIndex].RootPage := AOldTree.RootPage();
      Changed := True;
    end;
  if AShadowTree <> nil then
    if AShadowTree.RootPage() <> FIndexDefs[AIndex].RebuildRootPage then
    begin
      FIndexDefs[AIndex].RebuildRootPage := AShadowTree.RootPage();
      Changed := True;
    end;
  if Changed then
    FCatalog.UpdateIndexDef(FIndexDefs[AIndex]);
end;

procedure TSuzuneCollection.ApplyKeyDiff(ATree: TSuzuneBTree;
  const ADocKey: string; AOldKeys, ANewKeys: TStringList);
var
  J: Int;
begin
  for J := 0 to AOldKeys.Count - 1 do
    if ANewKeys.IndexOf(AOldKeys[J]) < 0 then
      RemovePosting(ATree, AOldKeys[J], ADocKey);
  for J := 0 to ANewKeys.Count - 1 do
    if AOldKeys.IndexOf(ANewKeys[J]) < 0 then
      AddPosting(ATree, ANewKeys[J], ADocKey);
end;

function TSuzuneCollection.FindIndexDef(const AName: string): Int;
var
  I: Int;
begin
  for I := 0 to High(FIndexDefs) do
    if FIndexDefs[I].Name = AName then
    begin
      Result := I;
      Exit;
    end;
  Result := -1;
end;

procedure TSuzuneCollection.FreeRebuildTree(const ADef: TIndexDef);
var
  Tree: TSuzuneBTree;
begin
  if ADef.RebuildRootPage <> 0 then
  begin
    Tree := TSuzuneBTree.Create(FTx, ADef.RebuildRootPage);
    Tree.FreeTree();
  end;
end;

procedure TSuzuneCollection.ClearRebuildStateAndCatalog(AIndex: Int);
var
  OldDef: TIndexDef;
begin
  OldDef := FIndexDefs[AIndex];
  FIndexDefs[AIndex].RebuildRootPage := 0;
  FIndexDefs[AIndex].RebuildLastKey := '';
  FIndexDefs[AIndex].RebuildSessionId := 0;
  FIndexDefs[AIndex].RebuildToken := 0;
  try
    FCatalog.UpdateIndexDef(FIndexDefs[AIndex]);
  except
    FIndexDefs[AIndex] := OldDef;
    raise;
  end;
  FreeRebuildTree(OldDef);
end;

procedure TSuzuneCollection.AddPosting(ATree: TSuzuneBTree;
  const AValueKey, ADocKey: string);
var
  Keys: TStringList;
  Raw: string;
begin
  Keys := TStringList.Create();
  if ATree.Get(AValueKey, Raw) then
    DecodePostingList(Raw, Keys);
  if Keys.IndexOf(ADocKey) < 0 then
  begin
    Keys.Add(ADocKey);
    ATree.Put(AValueKey, EncodePostingList(Keys));
  end;
end;

procedure TSuzuneCollection.RemovePosting(ATree: TSuzuneBTree;
  const AValueKey, ADocKey: string);
var
  Keys: TStringList;
  Raw: string;
  Idx: Int;
begin
  if not ATree.Get(AValueKey, Raw) then Exit;
  Keys := TStringList.Create();
  DecodePostingList(Raw, Keys);
  Idx := Keys.IndexOf(ADocKey);
  if Idx < 0 then Exit;
  Keys.Delete(Idx);
  if Keys.Count = 0 then
    ATree.Delete(AValueKey)
  else
    ATree.Put(AValueKey, EncodePostingList(Keys));
end;

procedure TSuzuneCollection.IndexInsertDoc(const ADocKey: string;
  ADoc: TJSONObject);
var
  I, J: Int;
  Def: TIndexDef;
  Tree, ShadowTree: TSuzuneBTree;
  Keys: TStringList;
begin
  for I := 0 to High(FIndexDefs) do
  begin
    Def := FIndexDefs[I];
    if not DocMatchesIndexFilter(ADoc, FIndexFilters[I]) then
      Continue;
    Tree := TSuzuneBTree.Create(FTx, Def.RootPage);
    Keys := EncodeCompositeIndexKeys(ADoc, Def.Fields, Def.Sparse,
      Def.EncodingVersion);
    for J := 0 to Keys.Count - 1 do
      AddPosting(Tree, Keys[J], ADocKey);
    ShadowTree := nil;
    if Def.RebuildSessionId <> 0 then
    begin
      ShadowTree := TSuzuneBTree.Create(FTx, Def.RebuildRootPage);
      Keys := EncodeCompositeIndexKeys(ADoc, Def.Fields, Def.Sparse,
        IndexEncodingCurrent);
      for J := 0 to Keys.Count - 1 do
        AddPosting(ShadowTree, Keys[J], ADocKey);
    end;
    SyncIndexRoots(I, Tree, ShadowTree);
  end;
end;

procedure TSuzuneCollection.IndexDeleteDoc(const ADocKey: string;
  ADoc: TJSONObject);
var
  I, J: Int;
  Def: TIndexDef;
  Tree, ShadowTree: TSuzuneBTree;
  Keys: TStringList;
begin
  for I := 0 to High(FIndexDefs) do
  begin
    Def := FIndexDefs[I];
    if not DocMatchesIndexFilter(ADoc, FIndexFilters[I]) then
      Continue;
    Tree := TSuzuneBTree.Create(FTx, Def.RootPage);
    Keys := EncodeCompositeIndexKeys(ADoc, Def.Fields, Def.Sparse,
      Def.EncodingVersion);
    for J := 0 to Keys.Count - 1 do
      RemovePosting(Tree, Keys[J], ADocKey);
    ShadowTree := nil;
    if Def.RebuildSessionId <> 0 then
    begin
      ShadowTree := TSuzuneBTree.Create(FTx, Def.RebuildRootPage);
      Keys := EncodeCompositeIndexKeys(ADoc, Def.Fields, Def.Sparse,
        IndexEncodingCurrent);
      for J := 0 to Keys.Count - 1 do
        RemovePosting(ShadowTree, Keys[J], ADocKey);
    end;
    SyncIndexRoots(I, Tree, ShadowTree);
  end;
end;

procedure TSuzuneCollection.IndexUpdateDoc(const ADocKey: string;
  AOldDoc, ANewDoc: TJSONObject);
var
  I: Int;
  Def: TIndexDef;
  Tree, ShadowTree: TSuzuneBTree;
  OldKeys, NewKeys, OldShadowKeys, NewShadowKeys: TStringList;
  OldMatch, NewMatch: Boolean;
begin
  for I := 0 to High(FIndexDefs) do
  begin
    Def := FIndexDefs[I];
    OldMatch := DocMatchesIndexFilter(AOldDoc, FIndexFilters[I]);
    NewMatch := DocMatchesIndexFilter(ANewDoc, FIndexFilters[I]);
    if (not OldMatch) and (not NewMatch) then
      Continue;

    Tree := TSuzuneBTree.Create(FTx, Def.RootPage);
    OldKeys := TStringList.Create();
    NewKeys := TStringList.Create();
    if OldMatch then
      OldKeys := EncodeCompositeIndexKeys(AOldDoc, Def.Fields, Def.Sparse,
        Def.EncodingVersion);
    if NewMatch then
      NewKeys := EncodeCompositeIndexKeys(ANewDoc, Def.Fields, Def.Sparse,
        Def.EncodingVersion);
    ApplyKeyDiff(Tree, ADocKey, OldKeys, NewKeys);

    ShadowTree := nil;
    if Def.RebuildSessionId <> 0 then
    begin
      ShadowTree := TSuzuneBTree.Create(FTx, Def.RebuildRootPage);
      OldShadowKeys := TStringList.Create();
      NewShadowKeys := TStringList.Create();
      if OldMatch then
        OldShadowKeys := EncodeCompositeIndexKeys(AOldDoc, Def.Fields,
          Def.Sparse, IndexEncodingCurrent);
      if NewMatch then
        NewShadowKeys := EncodeCompositeIndexKeys(ANewDoc, Def.Fields,
          Def.Sparse, IndexEncodingCurrent);
      ApplyKeyDiff(ShadowTree, ADocKey, OldShadowKeys, NewShadowKeys);
    end;

    SyncIndexRoots(I, Tree, ShadowTree);
  end;
end;

procedure AddUsedIndexName(AList: TStringList; const AName: string);
begin
  if (AName <> '') and (AList.IndexOf(AName) < 0) then
    AList.Add(AName);
end;

function UnionCandidateLists(A, B: TStringList): TStringList;
var
  I: Int;
begin
  Result := TStringList.Create();
  Result.Sorted := True;
  Result.Duplicates := dupIgnore;
  for I := 0 to A.Count - 1 do
    Result.Add(A[I]);
  for I := 0 to B.Count - 1 do
    Result.Add(B[I]);
end;

function IntersectCandidateLists(A, B: TStringList): TStringList;
var
  I: Int;
begin
  Result := TStringList.Create();
  Result.Sorted := True;
  Result.Duplicates := dupIgnore;
  if A.Count <= B.Count then
  begin
    for I := 0 to A.Count - 1 do
      if B.IndexOf(A[I]) >= 0 then
        Result.Add(A[I]);
  end
  else
  begin
    for I := 0 to B.Count - 1 do
      if A.IndexOf(B[I]) >= 0 then
        Result.Add(B[I]);
  end;
end;

function TSuzuneCollection.CollectFilterCandidates(AFilter: TJSONObject;
  AUsedIndexes: TStringList): TStringList;
var
  I, J, K, Kind, BestIndex, BestKind, BestScore, RangeOp, BestRangeOp,
    Score: Int;
  TrialPrefixes, BestPrefixes: TStringList;
  RangeKey, BestRangeKey: string;
  Acc, BranchCandidates, OrCandidates: TStringList;
  PendingUsed, BranchUsed: TStringList;
  Name: string;
  Cond: TJSONData;
  Arr: TJSONArray;
  AllPlanned: Boolean;
begin
  PendingUsed := TStringList.Create();
  Acc := nil;

  // Best single-index plan over the conjunctive part of this filter.
  BestIndex := -1;
  BestScore := -1;
  BestKind := -1;
  BestPrefixes := nil;
  BestRangeOp := 0;
  BestRangeKey := '';

  for I := 0 to High(FIndexDefs) do
  begin
    if BuildIndexPlan(AFilter, FIndexDefs[I], FIndexFilters[I], Kind,
      TrialPrefixes,
      RangeOp, RangeKey, Score) then
    begin
      if Score > BestScore then
      begin
        BestIndex := I;
        BestScore := Score;
        BestKind := Kind;
        BestPrefixes := TrialPrefixes;
        BestRangeOp := RangeOp;
        BestRangeKey := RangeKey;
      end;
    end;
  end;

  if BestIndex >= 0 then
  begin
    AddUsedIndexName(PendingUsed, FIndexDefs[BestIndex].Name);
    Acc := CollectIndexPlanCandidates(FTx, FIndexDefs[BestIndex],
      BestKind, BestPrefixes, BestRangeOp, BestRangeKey);
  end;

  // Logical clauses combine with the conjunctive plan above.
  for I := 0 to AFilter.Count - 1 do
  begin
    Name := AFilter.Names[I];
    Cond := AFilter.ItemsByIndex[I];

    if Name = '$or' then
    begin
      if not (Cond is TJSONArray) then
        Continue;
      Arr := TJSONArray(Cond);
      BranchUsed := TStringList.Create();
      if Arr.Count = 0 then
      begin
        OrCandidates := TStringList.Create();
        OrCandidates.Sorted := True;
        OrCandidates.Duplicates := dupIgnore;
      end
      else
      begin
        OrCandidates := nil;
        AllPlanned := True;
        for J := 0 to Arr.Count - 1 do
        begin
          if not (Arr[J] is TJSONObject) then
          begin
            AllPlanned := False;
            Break;
          end;
          BranchCandidates := CollectFilterCandidates(
            TJSONObject(Arr[J]), BranchUsed);
          if BranchCandidates = nil then
          begin
            AllPlanned := False;
            Break;
          end;
          if OrCandidates = nil then
            OrCandidates := BranchCandidates
          else
            OrCandidates := UnionCandidateLists(OrCandidates,
              BranchCandidates);
        end;
        if not AllPlanned then
          OrCandidates := nil;
      end;

      if OrCandidates <> nil then
      begin
        for J := 0 to BranchUsed.Count - 1 do
          AddUsedIndexName(PendingUsed, BranchUsed[J]);
        if Acc = nil then
          Acc := OrCandidates
        else
          Acc := IntersectCandidateLists(Acc, OrCandidates);
      end;
      Continue;
    end;

    if Name = '$and' then
    begin
      if not (Cond is TJSONArray) then
        Continue;
      Arr := TJSONArray(Cond);
      for J := 0 to Arr.Count - 1 do
      begin
        if not (Arr[J] is TJSONObject) then
          Continue;
        BranchUsed := TStringList.Create();
        BranchCandidates := CollectFilterCandidates(TJSONObject(Arr[J]),
          BranchUsed);
        if BranchCandidates = nil then
          Continue;
        for K := 0 to BranchUsed.Count - 1 do
          AddUsedIndexName(PendingUsed, BranchUsed[K]);
        if Acc = nil then
          Acc := BranchCandidates
        else
          Acc := IntersectCandidateLists(Acc, BranchCandidates);
      end;
    end;
  end;

  Result := Acc;
  if Result <> nil then
  begin
    for I := 0 to PendingUsed.Count - 1 do
      AddUsedIndexName(AUsedIndexes, PendingUsed[I]);
  end;
end;

function TSuzuneCollection.CollectIndexCandidates(AFilter: TJSONObject): TStringList;
var
  UsedIndexes: TStringList;
  I: Int;
  S: string;
begin
  UsedIndexes := TStringList.Create();
  Result := CollectFilterCandidates(AFilter, UsedIndexes);
  if Result = nil then
  begin
    FLastIndexUsed := '';
    Exit;
  end;

  UsedIndexes.Sort();
  S := '';
  for I := 0 to UsedIndexes.Count - 1 do
  begin
    if I > 0 then
      S := S + ',';
    S := S + UsedIndexes[I];
  end;
  FLastIndexUsed := S;
end;

procedure TSuzuneCollection.ValidateUniquePostings(ATree: TSuzuneBTree;
  ANewKeys, AUpdated: TDictionary<string, Boolean>;
  const AIndexName: string);
var
  Posting: TStringList;
  KeyList: TList<string>;
  Raw, Key: string;
  J, K: Int;
begin
  KeyList := ANewKeys.Keys();
  for J := 0 to KeyList.Count - 1 do
  begin
    Key := KeyList[J];
    if ATree.Get(Key, Raw) then
    begin
      Posting := TStringList.Create();
      DecodePostingList(Raw, Posting);
      for K := 0 to Posting.Count - 1 do
        if not AUpdated.ContainsKey(Posting[K]) then
          raise ESuzuneDuplicateKeyError.Create(
            'Duplicate key for unique index: ' + AIndexName);
    end;
  end;
end;

procedure TSuzuneCollection.ValidateIndexBatch(AKeys: TStringList;
  ANewDocs: TList<TJSONObject>);
var
  I, J, K: Int;
  Def: TIndexDef;
  AFilter: TJSONObject;
  Keys: TStringList;
  Tree, ShadowTree: TSuzuneBTree;
  Updated, NewKeys, ShadowKeys: TDictionary<string, Boolean>;
begin
  Updated := TDictionary<string, Boolean>.Create();
  for I := 0 to AKeys.Count - 1 do
    Updated.Add(AKeys[I], True);

  for I := 0 to High(FIndexDefs) do
  begin
    Def := FIndexDefs[I];
    AFilter := FIndexFilters[I];
    if Def.Unique then
    begin
      NewKeys := TDictionary<string, Boolean>.Create();
      for J := 0 to ANewDocs.Count - 1 do
      begin
        if not DocMatchesIndexFilter(ANewDocs[J], AFilter) then
          Continue;
        Keys := EncodeCompositeIndexKeys(ANewDocs[J], Def.Fields, Def.Sparse,
          Def.EncodingVersion);
        for K := 0 to Keys.Count - 1 do
        begin
          if NewKeys.ContainsKey(Keys[K]) then
            raise ESuzuneDuplicateKeyError.Create(
              'Duplicate key for unique index: ' + Def.Name);
          NewKeys.Add(Keys[K], True);
        end;
      end;
      Tree := TSuzuneBTree.Create(FTx, Def.RootPage);
      ValidateUniquePostings(Tree, NewKeys, Updated, Def.Name);

      if Def.RebuildSessionId <> 0 then
      begin
        ShadowKeys := TDictionary<string, Boolean>.Create();
        for J := 0 to ANewDocs.Count - 1 do
        begin
          if not DocMatchesIndexFilter(ANewDocs[J], AFilter) then
            Continue;
          Keys := EncodeCompositeIndexKeys(ANewDocs[J], Def.Fields,
            Def.Sparse, IndexEncodingCurrent);
          for K := 0 to Keys.Count - 1 do
          begin
            if ShadowKeys.ContainsKey(Keys[K]) then
              raise ESuzuneDuplicateKeyError.Create(
                'Duplicate key for unique index: ' + Def.Name);
            ShadowKeys.Add(Keys[K], True);
          end;
        end;
        ShadowTree := TSuzuneBTree.Create(FTx, Def.RebuildRootPage);
        ValidateUniquePostings(ShadowTree, ShadowKeys, Updated, Def.Name);
      end;
    end
    else
    begin
      // Non-unique indexes only need to pre-validate key encoding/length for
      // the documents that will be indexed (both old and shadow encodings).
      for J := 0 to ANewDocs.Count - 1 do
      begin
        if not DocMatchesIndexFilter(ANewDocs[J], AFilter) then
          Continue;
        Keys := EncodeCompositeIndexKeys(ANewDocs[J], Def.Fields, Def.Sparse,
          Def.EncodingVersion);
        if Def.RebuildSessionId <> 0 then
          Keys := EncodeCompositeIndexKeys(ANewDocs[J], Def.Fields,
            Def.Sparse, IndexEncodingCurrent);
      end;
    end;
  end;
end;

function TSuzuneCollection.BuildIndexTree(const AName: string;
  const AFields: array of string; AUnique, ASparse: Boolean;
  AFilter: TJSONObject; AEncodingVersion: Int): TSuzuneBTree;
var
  Tree: TSuzuneBTree;
  Key, Raw: string;
  More: Boolean;
  Parsed: TJSONData;
  Doc: TJSONObject;
  Keys: TStringList;
  J: Int;
begin
  Tree := TSuzuneBTree.Create(FTx, 0);
  try
    More := FTree.First(Key, Raw);
    while More do
    begin
      if Length(Key) > 0 then
      begin
        Parsed := GetJSON(Raw);
        if not (Parsed is TJSONObject) then
          raise ESuzuneCorruptError.Create(
            'Collection document is not an object');
        Doc := TJSONObject(Parsed);
        if DocMatchesIndexFilter(Doc, AFilter) then
        begin
          Keys := EncodeCompositeIndexKeys(Doc, AFields, ASparse,
            AEncodingVersion);
          for J := 0 to Keys.Count - 1 do
          begin
            if AUnique and PostingHasOtherDoc(Tree, Keys[J], Key) then
              raise ESuzuneDuplicateKeyError.Create(
                'Duplicate key for unique index: ' + AName);
            AddPosting(Tree, Keys[J], Key);
          end;
        end;
      end;
      More := FTree.Next(Key, Raw);
    end;
  except
    Tree.FreeTree();
    raise;
  end;
  Result := Tree;
end;

function TSuzuneCollection.BuildIndex(const AName: string;
  const AFields: array of string; AOptions: TIndexOptions;
  const AFilterJSON: string): TIndexDef;
var
  Existing: TIndexDef;
  Tree: TSuzuneBTree;
  FilterObj: TJSONObject;
  FilterText: string;
  I: Int;
  IsUnique, IsSparse: Boolean;
begin
  IsUnique := ioUnique in AOptions;
  IsSparse := ioSparse in AOptions;
  if Length(AName) = 0 then
    raise ESuzuneError.Create('Index name must not be empty');
  if Length(AFields) = 0 then
    raise ESuzuneError.Create('Index must have at least one field');
  for I := 0 to High(AFields) do
    if Length(AFields[I]) = 0 then
      raise ESuzuneError.Create('Index field path must not be empty');
  FilterText := Trim(AFilterJSON);
  FilterObj := ParseIndexFilter(FilterText);
  if FCatalog.FindIndex(FDef.Name, AName, Existing) then
    raise ESuzuneError.Create('Index already exists: ' + AName);

  Tree := BuildIndexTree(AName, AFields, IsUnique, IsSparse,
    FilterObj, IndexEncodingCurrent);

  try
    Result := FCatalog.RegisterIndexDef(FDef.Name, AName, AFields, IsUnique,
      IsSparse, Tree.RootPage(), IndexEncodingCurrent, FilterText);
  except
    Tree.FreeTree();
    raise;
  end;

  SetLength(FIndexDefs, Length(FIndexDefs) + 1);
  FIndexDefs[High(FIndexDefs)] := Result;
  SetLength(FIndexFilters, Length(FIndexDefs));
  FIndexFilters[High(FIndexFilters)] := FilterObj;
end;

function TSuzuneCollection.CreateIndex(const AName, AFieldPath: string;
  AOptions: TIndexOptions = []): TIndexDef;
begin
  Result := BuildIndex(AName, [AFieldPath], AOptions, '');
end;

function TSuzuneCollection.CreateUniqueIndex(const AName,
  AFieldPath: string; AOptions: TIndexOptions = []): TIndexDef;
begin
  Result := BuildIndex(AName, [AFieldPath], AOptions + [ioUnique], '');
end;

function TSuzuneCollection.CreateCompositeIndex(const AName: string;
  const AFields: array of string;
  AOptions: TIndexOptions = []): TIndexDef;
begin
  Result := BuildIndex(AName, AFields, AOptions, '');
end;

function TSuzuneCollection.CreatePartialIndex(const AName, AFieldPath,
  AFilterJSON: string): TIndexDef;
begin
  Result := BuildIndex(AName, [AFieldPath], [], AFilterJSON);
end;

function TSuzuneCollection.CreatePartialUniqueIndex(const AName,
  AFieldPath, AFilterJSON: string): TIndexDef;
begin
  Result := BuildIndex(AName, [AFieldPath], [ioUnique], AFilterJSON);
end;

function TSuzuneCollection.CreateCompositePartialIndex(const AName: string;
  const AFields: array of string; const AFilterJSON: string): TIndexDef;
begin
  Result := BuildIndex(AName, AFields, [], AFilterJSON);
end;

function TSuzuneCollection.CreateCompositePartialUniqueIndex(
  const AName: string; const AFields: array of string;
  const AFilterJSON: string): TIndexDef;
begin
  Result := BuildIndex(AName, AFields, [ioUnique], AFilterJSON);
end;

function TSuzuneCollection.RebuildIndex(const AName: string): Boolean;
var
  I: Int;
  OldDef, NewDef: TIndexDef;
  NewTree, OldTree: TSuzuneBTree;
begin
  if FTx.ReadOnly then
    raise ESuzuneStateError.Create('Cannot write in a read-only transaction');

  I := FindIndexDef(AName);
  if I < 0 then
  begin
    Result := False;
    Exit;
  end;

  OldDef := FIndexDefs[I];
  NewTree := BuildIndexTree(AName, OldDef.Fields, OldDef.Unique,
    OldDef.Sparse, FIndexFilters[I], IndexEncodingCurrent);
  NewDef := OldDef;
  NewDef.RootPage := NewTree.RootPage();
  NewDef.EncodingVersion := IndexEncodingCurrent;
  NewDef.RebuildRootPage := 0;
  NewDef.RebuildLastKey := '';
  NewDef.RebuildSessionId := 0;
  NewDef.RebuildToken := 0;

  try
    FCatalog.UpdateIndexDef(NewDef);
  except
    // Restore the old definition before reclaiming the new tree. If the
    // catalog cannot be restored, leave the new tree allocated: the caller
    // must roll the transaction back.
    try
      FCatalog.UpdateIndexDef(OldDef);
      NewTree.FreeTree();
    except
      on E2: Exception do ;
    end;
    raise;
  end;

  OldTree := TSuzuneBTree.Create(FTx, OldDef.RootPage);
  FIndexDefs[I] := NewDef;
  OldTree.FreeTree();
  FreeRebuildTree(OldDef);
  Result := True;
end;

function TSuzuneCollection.RebuildIndexes(): Int;
var
  I, J: Int;
  OldDef, NewDef: TIndexDef;
  NewTree: TSuzuneBTree;
  NewTrees: array of TSuzuneBTree;
  NewDefs: TIndexDefArray;
  OldRoots: array of TPageNo;
  OldShadows: array of TPageNo;
  OldTree: TSuzuneBTree;
  ShadowTree: TSuzuneBTree;
  Installed: Int;
  Restored: Boolean;
begin
  if FTx.ReadOnly then
    raise ESuzuneStateError.Create('Cannot write in a read-only transaction');

  SetLength(NewTrees, Length(FIndexDefs));
  SetLength(NewDefs, Length(FIndexDefs));
  try
    for I := 0 to High(FIndexDefs) do
    begin
      OldDef := FIndexDefs[I];
      NewTree := BuildIndexTree(OldDef.Name, OldDef.Fields, OldDef.Unique,
        OldDef.Sparse, FIndexFilters[I], IndexEncodingCurrent);
      NewTrees[I] := NewTree;
      NewDef := OldDef;
      NewDef.RootPage := NewTree.RootPage();
      NewDef.EncodingVersion := IndexEncodingCurrent;
      NewDef.RebuildRootPage := 0;
      NewDef.RebuildLastKey := '';
      NewDef.RebuildSessionId := 0;
      NewDef.RebuildToken := 0;
      NewDefs[I] := NewDef;
    end;
  except
    for J := 0 to High(NewTrees) do
      if NewTrees[J] <> nil then
        NewTrees[J].FreeTree();
    raise;
  end;

  Installed := 0;
  for I := 0 to High(NewDefs) do
  begin
    try
      FCatalog.UpdateIndexDef(NewDefs[I]);
      Inc(Installed);
    except
      // Best-effort in-memory rollback of any definitions already replaced
      // (and of the current one, in case it was written before the error).
      Restored := True;
      try
        FCatalog.UpdateIndexDef(FIndexDefs[I]);
      except
        on E2: Exception do Restored := False;
      end;
      for J := Installed - 1 downto 0 do
      begin
        if Restored then
        begin
          try
            FCatalog.UpdateIndexDef(FIndexDefs[J]);
          except
            on E2: Exception do Restored := False;
          end;
        end;
      end;
      if Restored then
        for J := 0 to High(NewTrees) do
          NewTrees[J].FreeTree();
      raise;
    end;
  end;

  SetLength(OldRoots, Length(FIndexDefs));
  SetLength(OldShadows, Length(FIndexDefs));
  for I := 0 to High(NewDefs) do
  begin
    OldRoots[I] := FIndexDefs[I].RootPage;
    OldShadows[I] := FIndexDefs[I].RebuildRootPage;
    FIndexDefs[I] := NewDefs[I];
  end;
  for I := 0 to High(OldRoots) do
  begin
    OldTree := TSuzuneBTree.Create(FTx, OldRoots[I]);
    OldTree.FreeTree();
    if OldShadows[I] <> 0 then
    begin
      ShadowTree := TSuzuneBTree.Create(FTx, OldShadows[I]);
      ShadowTree.FreeTree();
    end;
  end;

  Result := Length(NewDefs);
end;

function TSuzuneCollection.BeginOnlineRebuildToken(const AName: string;
  out AToken: Int64): Boolean;
var
  I: Int;
  OldDef: TIndexDef;
  Shadow: TSuzuneBTree;
begin
  AToken := 0;
  if FTx.ReadOnly then
    raise ESuzuneStateError.Create('Cannot write in a read-only transaction');
  I := FindIndexDef(AName);
  if I < 0 then
  begin
    Result := False;
    Exit;
  end;
  OldDef := FIndexDefs[I];
  if FIndexDefs[I].RebuildSessionId <> 0 then
  begin
    if FIndexDefs[I].RebuildSessionId = FTx.Database.SessionId then
      raise ESuzuneStateError.Create(
        'Index rebuild is already in progress: ' + AName);
  end;

  Shadow := TSuzuneBTree.Create(FTx, 0);
  FIndexDefs[I].RebuildRootPage := Shadow.RootPage();
  FIndexDefs[I].RebuildLastKey := '';
  FIndexDefs[I].RebuildSessionId := FTx.Database.SessionId;
  FIndexDefs[I].RebuildToken := FTx.Database.NewRebuildToken();
  try
    FCatalog.UpdateIndexDef(FIndexDefs[I]);
  except
    Shadow.FreeTree();
    FIndexDefs[I] := OldDef;
    raise;
  end;
  // Only reclaim a stale shadow tree after the catalog points at the new
  // attempt's shadow root.
  if OldDef.RebuildSessionId <> 0 then
    FreeRebuildTree(OldDef);
  AToken := FIndexDefs[I].RebuildToken;
  Result := True;
end;

function TSuzuneCollection.BeginOnlineRebuild(const AName: string): Boolean;
var
  Token: Int64;
begin
  Result := BeginOnlineRebuildToken(AName, Token);
end;

function TSuzuneCollection.AdvanceOnlineRebuildToken(const AName: string;
  ABatchSize: Int; AExpectedToken: Int64; out ADone: Boolean): Int;
var
  I, J, Count: Int;
  Def: TIndexDef;
  Shadow, OldTree: TSuzuneBTree;
  OldRoot: TPageNo;
  More: Boolean;
  Key, Raw, LastKey: string;
  Parsed: TJSONData;
  Doc: TJSONObject;
  Keys: TStringList;
  CatalogCleared: Boolean;
begin
  if FTx.ReadOnly then
    raise ESuzuneStateError.Create('Cannot write in a read-only transaction');
  if ABatchSize <= 0 then
    raise ESuzuneError.Create('Rebuild batch size must be positive');
  ADone := False;
  I := FindIndexDef(AName);
  if I < 0 then
    raise ESuzuneError.Create('Index not found: ' + AName);
  Def := FIndexDefs[I];
  if Def.RebuildSessionId = 0 then
    raise ESuzuneStateError.Create('No index rebuild is active: ' + AName);
  if Def.RebuildSessionId <> FTx.Database.SessionId then
    raise ESuzuneStateError.Create(
      'Index rebuild belongs to a different database session: ' + AName);
  if (AExpectedToken <> 0) and (Def.RebuildToken <> AExpectedToken) then
    raise ESuzuneStateError.Create(
      'Index rebuild belongs to a different rebuild attempt: ' + AName);

  Shadow := TSuzuneBTree.Create(FTx, Def.RebuildRootPage);
  LastKey := Def.RebuildLastKey;
  Count := 0;
  try
    More := FTree.SeekGT(LastKey, Key, Raw);
    while More and (Count < ABatchSize) do
    begin
      LastKey := Key;
      if Length(Key) > 0 then
      begin
        Parsed := GetJSON(Raw);
        if not (Parsed is TJSONObject) then
          raise ESuzuneCorruptError.Create(
            'Collection document is not an object');
        Doc := TJSONObject(Parsed);
        if DocMatchesIndexFilter(Doc, FIndexFilters[I]) then
        begin
          Keys := EncodeCompositeIndexKeys(Doc, Def.Fields, Def.Sparse,
            IndexEncodingCurrent);
          for J := 0 to Keys.Count - 1 do
          begin
            if Def.Unique and PostingHasOtherDoc(Shadow, Keys[J], Key) then
              raise ESuzuneDuplicateKeyError.Create(
                'Duplicate key for unique index: ' + Def.Name);
            AddPosting(Shadow, Keys[J], Key);
          end;
        end;
        Inc(Count);
      end;
      More := FTree.Next(Key, Raw);
    end;
  except
    // Abort this rebuild in the current transaction so the old index stays
    // usable if the caller catches the error and commits.
    CatalogCleared := False;
    try
      FIndexDefs[I].RebuildRootPage := 0;
      FIndexDefs[I].RebuildLastKey := '';
      FIndexDefs[I].RebuildSessionId := 0;
      FIndexDefs[I].RebuildToken := 0;
      FCatalog.UpdateIndexDef(FIndexDefs[I]);
      CatalogCleared := True;
      Shadow.FreeTree();
    except
      on E2: Exception do
        // Catalog still references the previous committed shadow root.
        // Restore the cached definition and leave Shadow allocated; the
        // caller should roll the transaction back.
        if not CatalogCleared then
          FIndexDefs[I] := Def;
    end;
    raise;
  end;

  if not More then
  begin
    OldRoot := Def.RootPage;
    Def.RootPage := Shadow.RootPage();
    Def.EncodingVersion := IndexEncodingCurrent;
    Def.RebuildRootPage := 0;
    Def.RebuildLastKey := '';
    Def.RebuildSessionId := 0;
    Def.RebuildToken := 0;
    FCatalog.UpdateIndexDef(Def);
    FIndexDefs[I] := Def;
    OldTree := TSuzuneBTree.Create(FTx, OldRoot);
    OldTree.FreeTree();
    ADone := True;
  end
  else
  begin
    Def.RebuildRootPage := Shadow.RootPage();
    Def.RebuildLastKey := LastKey;
    FCatalog.UpdateIndexDef(Def);
    FIndexDefs[I] := Def;
    ADone := False;
  end;
  Result := Count;
end;

function TSuzuneCollection.AdvanceOnlineRebuild(const AName: string;
  ABatchSize: Int; out ADone: Boolean): Int;
begin
  Result := AdvanceOnlineRebuildToken(AName, ABatchSize, 0, ADone);
end;

procedure TSuzuneCollection.AbortOnlineRebuildToken(const AName: string;
  AExpectedToken: Int64);
var
  I: Int;
begin
  if FTx.ReadOnly then
    raise ESuzuneStateError.Create('Cannot write in a read-only transaction');
  I := FindIndexDef(AName);
  if I < 0 then Exit;
  if FIndexDefs[I].RebuildSessionId = 0 then Exit;
  if (AExpectedToken <> 0) and
     (FIndexDefs[I].RebuildToken <> AExpectedToken) then
    Exit;
  ClearRebuildStateAndCatalog(I);
end;

procedure TSuzuneCollection.AbortOnlineRebuild(const AName: string);
begin
  AbortOnlineRebuildToken(AName, 0);
end;

function ReportMentionsIndex(const AReport, AName: string): Boolean;
var
  I, Start: Int;
begin
  Start := 0;
  for I := 0 to Length(AReport) - 1 do
    if AReport[I] = Ord(',') then
    begin
      if Copy(AReport, Start, I - Start) = AName then
      begin
        Result := True;
        Exit;
      end;
      Start := I + 1;
    end;
  Result := Copy(AReport, Start, Length(AReport) - Start) = AName;
end;

function TSuzuneCollection.DropIndex(const AName: string): Boolean;
var
  I, J: Int;
  Tree: TSuzuneBTree;
begin
  for I := 0 to High(FIndexDefs) do
    if FIndexDefs[I].Name = AName then
    begin
      if not FCatalog.DeleteIndexDef(FDef.Name, AName) then
      begin
        Result := False;
        Exit;
      end;
      Tree := TSuzuneBTree.Create(FTx, FIndexDefs[I].RootPage);
      Tree.FreeTree();
      FreeRebuildTree(FIndexDefs[I]);
      for J := I to High(FIndexDefs) - 1 do
        FIndexDefs[J] := FIndexDefs[J + 1];
      SetLength(FIndexDefs, Length(FIndexDefs) - 1);
      for J := I to High(FIndexFilters) - 1 do
        FIndexFilters[J] := FIndexFilters[J + 1];
      SetLength(FIndexFilters, Length(FIndexFilters) - 1);
      if ReportMentionsIndex(FLastIndexUsed, AName) then
        FLastIndexUsed := '';
      Result := True;
      Exit;
    end;
  Result := False;
end;

function TSuzuneCollection.IndexDefinitions(): TIndexDefArray;
var
  I: Int;
begin
  SetLength(Result, Length(FIndexDefs));
  for I := 0 to High(FIndexDefs) do
    Result[I] := FIndexDefs[I];
end;

function TSuzuneCollection.LastIndexUsed(): string;
begin
  Result := FLastIndexUsed;
end;

function TSuzuneCollection.NextId(): Int64;
var
  Raw: string;
begin
  if FTree.Get('', Raw) then
    Result := DecodeSortableInt64(Raw)
  else
    Result := 1;
end;

procedure TSuzuneCollection.SetNextId(AValue: Int64);
begin
  FTree.Put('', EncodeSortableInt64(AValue));
end;

function TSuzuneCollection.EncodeStringKey(const AValue: string): string;
begin
  if Length(AValue) + 1 > BTreeMaxKeyLength then
    raise ESuzuneError.Create('String _id is too long');
  Result := 's' + AValue;
end;

function TSuzuneCollection.EncodeIntKey(AValue: Int64): string;
begin
  Result := 'n' + EncodeSortableInt64(AValue);
end;

function TSuzuneCollection.EncodeIdKey(AId: TJSONData): string;
var
  N: TJSONNumber;
begin
  if AId is TJSONString then
  begin
    Result := EncodeStringKey(AId.AsString);
    Exit;
  end;

  if AId is TJSONNumber then
  begin
    N := TJSONNumber(AId);
    if not N.IsInteger then
      raise ESuzuneError.Create('Fractional _id values are not supported');
    Result := EncodeIntKey(N.AsInt64);
    Exit;
  end;

  raise ESuzuneError.Create('_id must be a string or an integer');
end;

function TSuzuneCollection.InsertOne(const ADocJSON: string): string;
var
  Parsed: TJSONData;
  Doc: TJSONObject;
  IdNode: TJSONData;
  Key, Raw: string;
  IdVal: Int64;
  AKeys: TStringList;
  NewDocs: TList<TJSONObject>;
begin
  Parsed := GetJSON(ADocJSON);
  if not (Parsed is TJSONObject) then
    raise ESuzuneError.Create('Document must be a JSON object');
  Doc := TJSONObject(Parsed);

  IdNode := Doc.Find('_id');
  if IdNode = nil then
  begin
    IdVal := NextId();
    while FTree.Exists(EncodeIntKey(IdVal)) do
      Inc(IdVal);
    SetNextId(IdVal + 1);
    Doc.Add('_id', IdVal);
    IdNode := Doc.Find('_id');
  end;

  Key := EncodeIdKey(IdNode);
  if FTree.Exists(Key) then
    raise ESuzuneError.Create('Duplicate _id');

  AKeys := TStringList.Create();
  AKeys.Add(Key);
  NewDocs := TList<TJSONObject>.Create();
  NewDocs.Add(Doc);
  ValidateIndexBatch(AKeys, NewDocs);

  Raw := Doc.AsJSON();
  FTree.Put(Key, Raw);
  IndexInsertDoc(Key, Doc);
  SyncRoot();
  Result := Raw;
end;

function TSuzuneCollection.TryExactIdKey(AFilter: TJSONObject;
  out AKey: string): Boolean;
var
  Cond, Candidate: TJSONData;
  Obj: TJSONObject;
begin
  Result := False;
  AKey := '';
  if (AFilter = nil) or (AFilter.Count = 0) then
    Exit;

  Cond := AFilter.Find('_id');
  if Cond = nil then
    Exit;

  Candidate := nil;
  if (Cond is TJSONString) or (Cond is TJSONNumber) then
    Candidate := Cond
  else if Cond is TJSONObject then
  begin
    Obj := TJSONObject(Cond);
    if Obj.Count = 1 then
      Candidate := Obj.Find('$eq');
  end;
  if Candidate = nil then
    Exit;
  if not ((Candidate is TJSONString) or
          ((Candidate is TJSONNumber) and
           TJSONNumber(Candidate).IsInteger)) then
    Exit;

  try
    AKey := EncodeIdKey(Candidate);
    Result := True;
  except
    on E: ESuzuneError do
    begin
      // An unencodable _id (for example one longer than the key limit)
      // cannot match a stored document; fall back to the normal scan path
      // so it behaves like any other non-matching filter.
      AKey := '';
      Result := False;
    end;
  end;
end;

procedure TSuzuneCollection.CollectMatchingDocs(AFilter: TJSONObject;
  ALimit: Int; const AWantRaw, AWantObjects: Boolean;
  AKeys, ARaws: TStringList; AObjects: TList<TJSONObject>);
var
  Key, Raw, PrimaryKey: string;
  More, Matched: Boolean;
  Parsed: TJSONData;
  Doc: TJSONObject;
  I: Int;
  Candidates: TStringList;
begin
  FLastIndexUsed := '';

  // Exact primary-key lookup: the B+tree is already ordered and keyed by
  // _id, so a scalar or single-$eq _id needs at most one tree lookup. The
  // full filter is still verified afterwards.
  if TryExactIdKey(AFilter, PrimaryKey) then
  begin
    if FTree.Get(PrimaryKey, Raw) then
    begin
      Parsed := GetJSON(Raw);
      if not (Parsed is TJSONObject) then
        raise ESuzuneCorruptError.Create(
          'Collection document is not an object');
      Doc := TJSONObject(Parsed);
      if MatchesFilter(Doc, AFilter) then
      begin
        AKeys.Add(PrimaryKey);
        if AWantRaw then
          ARaws.Add(Raw);
        if AWantObjects then
          AObjects.Add(Doc);
      end;
    end;
    Exit;
  end;

  // An empty filter needs no index plan and no JSON decoding unless parsed
  // objects were explicitly requested.
  if AFilter.Count = 0 then
    Candidates := nil
  else
    Candidates := CollectIndexCandidates(AFilter);

  if Candidates <> nil then
  begin
    for I := 0 to Candidates.Count - 1 do
    begin
      Key := Candidates[I];
      if not FTree.Get(Key, Raw) then
        Continue;
      Parsed := GetJSON(Raw);
      if not (Parsed is TJSONObject) then
        raise ESuzuneCorruptError.Create(
          'Collection document is not an object');
      Doc := TJSONObject(Parsed);
      if MatchesFilter(Doc, AFilter) then
      begin
        AKeys.Add(Key);
        if AWantRaw then
          ARaws.Add(Raw);
        if AWantObjects then
          AObjects.Add(Doc);
        if (ALimit > 0) and (AKeys.Count >= ALimit) then
          Break;
      end;
    end;
    Exit;
  end;

  More := FTree.First(Key, Raw);
  while More do
  begin
    if Length(Key) > 0 then
    begin
      Doc := nil;
      if AFilter.Count = 0 then
        Matched := True
      else
      begin
        Parsed := GetJSON(Raw);
        if not (Parsed is TJSONObject) then
          raise ESuzuneCorruptError.Create(
            'Collection document is not an object');
        Doc := TJSONObject(Parsed);
        Matched := MatchesFilter(Doc, AFilter);
      end;

      if Matched then
      begin
        if AWantObjects and (Doc = nil) then
        begin
          Parsed := GetJSON(Raw);
          if not (Parsed is TJSONObject) then
            raise ESuzuneCorruptError.Create(
              'Collection document is not an object');
          Doc := TJSONObject(Parsed);
        end;
        AKeys.Add(Key);
        if AWantRaw then
          ARaws.Add(Raw);
        if AWantObjects then
          AObjects.Add(Doc);
        if (ALimit > 0) and (AKeys.Count >= ALimit) then
          Break;
      end;
    end;
    More := FTree.Next(Key, Raw);
  end;
end;

function TSuzuneCollection.Find(const AFilterJSON: string): TSuzuneDocumentCursor;
var
  Filter: TJSONObject;
  Keys, Raws: TStringList;
  Objects: TList<TJSONObject>;
  Cursor: TSuzuneDocumentCursor;
  I: Int;
begin
  Filter := ParseFilter(AFilterJSON);
  Keys := TStringList.Create();
  Raws := TStringList.Create();
  Cursor := TSuzuneDocumentCursor.Create();
  if Filter.Count > 0 then
  begin
    Objects := TList<TJSONObject>.Create();
    CollectMatchingDocs(Filter, 0, True, True, Keys, Raws, Objects);
    for I := 0 to Keys.Count - 1 do
      Cursor.AddDoc(Raws[I], Objects[I]);
  end
  else
  begin
    CollectMatchingDocs(Filter, 0, True, False, Keys, Raws, nil);
    for I := 0 to Keys.Count - 1 do
      Cursor.Add(Raws[I]);
  end;
  Result := Cursor;
end;

function TSuzuneCollection.FindOne(const AFilterJSON: string;
  out ADocJSON: string): Boolean;
var
  Filter: TJSONObject;
  Keys, Raws: TStringList;
begin
  Filter := ParseFilter(AFilterJSON);
  Keys := TStringList.Create();
  Raws := TStringList.Create();
  CollectMatchingDocs(Filter, 1, True, False, Keys, Raws, nil);
  if Keys.Count = 0 then
  begin
    ADocJSON := '';
    Result := False;
    Exit;
  end;
  ADocJSON := Raws[0];
  Result := True;
end;

function TSuzuneCollection.Count(const AFilterJSON: string): Int;
var
  Filter: TJSONObject;
  Keys: TStringList;
begin
  Filter := ParseFilter(AFilterJSON);
  if Filter.Count = 0 then
  begin
    FLastIndexUsed := '';
    Result := FTree.CountKeys();
    if FTree.Exists('') then
      Dec(Result);
    Exit;
  end;
  Keys := TStringList.Create();
  CollectMatchingDocs(Filter, 0, False, False, Keys, nil, nil);
  Result := Keys.Count;
end;
procedure ValidateUpdate(const AUpdate: TJSONObject);
var
  OpIndex, FieldIndex: Int;
  OpName, FieldPath: string;
  OpData: TJSONData;
  Fields: TJSONObject;
begin
  if AUpdate = nil then
    raise ESuzuneError.Create('Update must be a JSON object');
  for OpIndex := 0 to AUpdate.Count - 1 do
  begin
    OpName := AUpdate.Names[OpIndex];
    OpData := AUpdate.ItemsByIndex[OpIndex];
    if (Length(OpName) = 0) or (OpName[0] <> Ord('$')) then
      raise ESuzuneError.Create('Update must use update operators');
    if (OpName <> '$set') and (OpName <> '$unset') and
       (OpName <> '$inc') and (OpName <> '$push') then
      raise ESuzuneError.Create('Unsupported update operator: ' + OpName);
    if not (OpData is TJSONObject) then
      raise ESuzuneError.Create('Update operator expects an object');

    Fields := TJSONObject(OpData);
    for FieldIndex := 0 to Fields.Count - 1 do
    begin
      FieldPath := Fields.Names[FieldIndex];
      if FieldPath = '' then
        raise ESuzuneError.Create('Update field name must not be empty');
      if (FieldPath = '_id') or (Copy(FieldPath, 0, 4) = '_id.') then
        raise ESuzuneError.Create('Cannot modify _id');
      if OpName = '$inc' then
        if not (Fields.ItemsByIndex[FieldIndex] is TJSONNumber) then
          raise ESuzuneError.Create('$inc expects a number');
    end;
  end;
end;

procedure TSuzuneCollection.ApplyUpdate(ADoc, AUpdate: TJSONObject);
var
  OpIndex, FieldIndex: Int;
  OpName, FieldPath: string;
  OpData, FieldValue: TJSONData;
  Fields: TJSONObject;
begin
  for OpIndex := 0 to AUpdate.Count - 1 do
  begin
    OpName := AUpdate.Names[OpIndex];
    OpData := AUpdate.ItemsByIndex[OpIndex];

    if (Length(OpName) = 0) or (OpName[0] <> Ord('$')) then
      raise ESuzuneError.Create('Update must use update operators');
    if not (OpData is TJSONObject) then
      raise ESuzuneError.Create('Update operator expects an object');

    Fields := TJSONObject(OpData);
    for FieldIndex := 0 to Fields.Count - 1 do
    begin
      FieldPath := Fields.Names[FieldIndex];
      FieldValue := Fields.ItemsByIndex[FieldIndex];

      if (FieldPath = '_id') or (Copy(FieldPath, 0, 4) = '_id.') then
        raise ESuzuneError.Create('Cannot modify _id');

      if OpName = '$set' then
        SetPath(ADoc, FieldPath, CloneJSON(FieldValue))
      else if OpName = '$unset' then
        UnsetPath(ADoc, FieldPath)
      else if OpName = '$inc' then
        IncPath(ADoc, FieldPath, FieldValue)
      else if OpName = '$push' then
        PushPath(ADoc, FieldPath, FieldValue)
      else
        raise ESuzuneError.Create('Unsupported update operator: ' + OpName);
    end;
  end;
end;

function TSuzuneCollection.UpdateOne(const AFilterJSON,
  AUpdateJSON: string): Boolean;
var
  Filter, UpdateObj: TJSONObject;
  Keys: TStringList;
  Objects: TList<TJSONObject>;
  Parsed: TJSONData;
  Doc, OldDoc: TJSONObject;
  AKeys: TStringList;
  NewDocs: TList<TJSONObject>;
begin
  Filter := ParseFilter(AFilterJSON);
  Parsed := GetJSON(AUpdateJSON);
  if not (Parsed is TJSONObject) then
    raise ESuzuneError.Create('Update must be a JSON object');
  UpdateObj := TJSONObject(Parsed);
  ValidateUpdate(UpdateObj);

  Keys := TStringList.Create();
  Objects := TList<TJSONObject>.Create();
  CollectMatchingDocs(Filter, 1, False, True, Keys, nil, Objects);
  if Keys.Count = 0 then
  begin
    Result := False;
    Exit;
  end;

  Doc := Objects[0];
  OldDoc := TJSONObject(CloneJSON(Doc));
  ApplyUpdate(Doc, UpdateObj);

  AKeys := TStringList.Create();
  AKeys.Add(Keys[0]);
  NewDocs := TList<TJSONObject>.Create();
  NewDocs.Add(Doc);
  ValidateIndexBatch(AKeys, NewDocs);

  FTree.Put(Keys[0], Doc.AsJSON());
  IndexUpdateDoc(Keys[0], OldDoc, Doc);
  SyncRoot();
  Result := True;
end;

function TSuzuneCollection.UpdateMany(const AFilterJSON,
  AUpdateJSON: string): Int;
var
  Filter, UpdateObj: TJSONObject;
  Keys: TStringList;
  Objects: TList<TJSONObject>;
  Parsed: TJSONData;
  Doc, OldDoc: TJSONObject;
  I: Int;
  AKeys: TStringList;
  OldDocs, NewDocs: TList<TJSONObject>;
begin
  Filter := ParseFilter(AFilterJSON);
  Parsed := GetJSON(AUpdateJSON);
  if not (Parsed is TJSONObject) then
    raise ESuzuneError.Create('Update must be a JSON object');
  UpdateObj := TJSONObject(Parsed);
  ValidateUpdate(UpdateObj);

  Keys := TStringList.Create();
  Objects := TList<TJSONObject>.Create();
  CollectMatchingDocs(Filter, 0, False, True, Keys, nil, Objects);
  AKeys := TStringList.Create();
  OldDocs := TList<TJSONObject>.Create();
  NewDocs := TList<TJSONObject>.Create();

  for I := 0 to Keys.Count - 1 do
  begin
    Doc := Objects[I];
    OldDoc := TJSONObject(CloneJSON(Doc));
    ApplyUpdate(Doc, UpdateObj);
    AKeys.Add(Keys[I]);
    OldDocs.Add(OldDoc);
    NewDocs.Add(Doc);
  end;

  ValidateIndexBatch(AKeys, NewDocs);

  for I := 0 to NewDocs.Count - 1 do
  begin
    FTree.Put(AKeys[I], NewDocs[I].AsJSON());
    IndexUpdateDoc(AKeys[I], OldDocs[I], NewDocs[I]);
  end;
  if NewDocs.Count > 0 then
    SyncRoot();
  Result := NewDocs.Count;
end;

function TSuzuneCollection.DeleteOne(const AFilterJSON: string): Boolean;
var
  Filter: TJSONObject;
  Keys: TStringList;
  Objects: TList<TJSONObject>;
  Doc: TJSONObject;
begin
  Filter := ParseFilter(AFilterJSON);
  Keys := TStringList.Create();
  Objects := TList<TJSONObject>.Create();
  CollectMatchingDocs(Filter, 1, False, True, Keys, nil, Objects);
  if Keys.Count = 0 then
  begin
    Result := False;
    Exit;
  end;
  Doc := Objects[0];
  Result := FTree.Delete(Keys[0]);
  if Result then
  begin
    IndexDeleteDoc(Keys[0], Doc);
    SyncRoot();
  end;
end;

function TSuzuneCollection.DeleteMany(const AFilterJSON: string): Int;
var
  Filter: TJSONObject;
  Keys: TStringList;
  Objects: TList<TJSONObject>;
  I: Int;
  Doc: TJSONObject;
begin
  Filter := ParseFilter(AFilterJSON);
  Keys := TStringList.Create();
  Objects := TList<TJSONObject>.Create();
  CollectMatchingDocs(Filter, 0, False, True, Keys, nil, Objects);
  Result := 0;
  for I := 0 to Keys.Count - 1 do
  begin
    Doc := Objects[I];
    if FTree.Delete(Keys[I]) then
    begin
      IndexDeleteDoc(Keys[I], Doc);
      Inc(Result);
    end;
  end;
  if Result > 0 then
    SyncRoot();
end;

// ---------------------------------------------------------------------------
// Aggregation pipeline
// ---------------------------------------------------------------------------

type
  TAggGroup = class
    Key: TJSONData;
    Docs: TList<TJSONObject>;
    constructor Create();
  end;

constructor TAggGroup.Create();
begin
  inherited Create();
  Key := nil;
  Docs := TList<TJSONObject>.Create();
end;

function EvalAggExpr(ADoc: TJSONObject; AExpr: TJSONData): TJSONData; forward;
function AggEvalCond(ADoc: TJSONObject; AOperand: TJSONData): TJSONData; forward;

function AggIsTruthy(AValue: TJSONData): Boolean;
begin
  Result := False;
  if AValue = nil then Exit;
  case AValue.JSONType of
    jtNull: Result := False;
    jtBoolean: Result := AValue.AsBoolean;
    jtNumber: Result := TJSONNumber(AValue).AsFloat <> 0.0;
  else
    Result := True;
  end;
end;

function AggValueIsNull(AValue: TJSONData): Boolean;
begin
  Result := (AValue = nil) or (AValue.JSONType = jtNull);
end;

function AggValuesEqual(A, B: TJSONData): Boolean;
begin
  if AggValueIsNull(A) or AggValueIsNull(B) then
    Result := AggValueIsNull(A) and AggValueIsNull(B)
  else
    Result := JSONValuesEqual(A, B);
end;

function AggAsNumber(AValue: TJSONData; const AOp: string): TJSONNumber;
begin
  if not (AValue is TJSONNumber) then
    raise ESuzuneError.Create(AOp + ' expects numeric arguments');
  Result := TJSONNumber(AValue);
end;

function AggRequireArrayOperand(const AOp: string;
  AOperand: TJSONData): TJSONArray;
begin
  if not (AOperand is TJSONArray) then
    raise ESuzuneError.Create(AOp + ' expects an array of arguments');
  Result := TJSONArray(AOperand);
end;

function AggArithmeticBinary(const AOp: string; ALeft,
  ARight: TJSONData): TJSONData;
var
  L, R: TJSONNumber;
begin
  if AggValueIsNull(ALeft) or AggValueIsNull(ARight) then
  begin
    Result := TJSONNull.Create();
    Exit;
  end;
  L := AggAsNumber(ALeft, AOp);
  R := AggAsNumber(ARight, AOp);
  if AOp = '$subtract' then
  begin
    if L.IsInteger and R.IsInteger then
      Result := TJSONNumber.CreateInt(L.AsInt64 - R.AsInt64)
    else
      Result := TJSONNumber.CreateFloat(L.AsFloat - R.AsFloat);
  end
  else
  begin
    if R.AsFloat = 0.0 then
      raise ESuzuneError.Create('$divide by zero');
    Result := TJSONNumber.CreateFloat(L.AsFloat / R.AsFloat);
  end;
end;

function AggEvalCond(ADoc: TJSONObject; AOperand: TJSONData): TJSONData;
var
  Arr: TJSONArray;
  Obj: TJSONObject;
  CondExpr, ThenExpr, ElseExpr, CV: TJSONData;
begin
  if AOperand is TJSONArray then
  begin
    Arr := TJSONArray(AOperand);
    if Arr.Count <> 3 then
      raise ESuzuneError.Create('$cond expects three arguments');
    CV := EvalAggExpr(ADoc, Arr[0]);
    if AggIsTruthy(CV) then
      Result := EvalAggExpr(ADoc, Arr[1])
    else
      Result := EvalAggExpr(ADoc, Arr[2]);
    Exit;
  end;
  if AOperand is TJSONObject then
  begin
    Obj := TJSONObject(AOperand);
    CondExpr := Obj.Find('if');
    ThenExpr := Obj.Find('then');
    ElseExpr := Obj.Find('else');
    if (CondExpr = nil) or (ThenExpr = nil) or (ElseExpr = nil) then
      raise ESuzuneError.Create('$cond object requires if, then and else');
    CV := EvalAggExpr(ADoc, CondExpr);
    if AggIsTruthy(CV) then
      Result := EvalAggExpr(ADoc, ThenExpr)
    else
      Result := EvalAggExpr(ADoc, ElseExpr);
    Exit;
  end;
  raise ESuzuneError.Create('$cond expects an array or an object');
end;

function EvalAggExpr(ADoc: TJSONObject; AExpr: TJSONData): TJSONData;
var
  Arr: TJSONArray;
  Obj, OutObj: TJSONObject;
  OutArr: TJSONArray;
  S, Op: string;
  I: Int;
  V, LeftV, RightV: TJSONData;
  N: TJSONNumber;
  SumInt: Int64;
  SumFloat: Float64;
  UseFloat, B: Boolean;
  Cmp: Int;
  Idx: Int64;
begin
  Result := nil;
  if AExpr = nil then Exit;

  if AExpr.JSONType = jtString then
  begin
    S := AExpr.AsString;
    if (Length(S) > 0) and (S[0] = Ord('$')) then
    begin
      if Length(S) = 1 then
        raise ESuzuneError.Create('Invalid aggregation field path: $');
      if S[1] = Ord('$') then
      begin
        if (S = '$$ROOT') or (S = '$$CURRENT') then
          Result := CloneJSON(ADoc)
        else if S = '$$REMOVE' then
          Result := nil
        else
          raise ESuzuneError.Create('Unsupported aggregation variable: ' + S);
      end
      else
      begin
        V := ADoc.FindPath(Copy(S, 1, Length(S) - 1));
        if V <> nil then
          Result := CloneJSON(V);
      end;
    end
    else
      Result := CloneJSON(AExpr);
    Exit;
  end;

  if AExpr.JSONType = jtArray then
  begin
    Arr := TJSONArray(AExpr);
    OutArr := TJSONArray.Create();
    for I := 0 to Arr.Count - 1 do
    begin
      V := EvalAggExpr(ADoc, Arr[I]);
      if V = nil then
        OutArr.AddNull()
      else
        OutArr.Add(V);
    end;
    Result := OutArr;
    Exit;
  end;

  if AExpr.JSONType = jtObject then
  begin
    Obj := TJSONObject(AExpr);
    if (Obj.Count = 1) and (Length(Obj.Names[0]) > 0) and
       (Obj.Names[0][0] = Ord('$')) then
    begin
      Op := Obj.Names[0];
      if Op = '$literal' then
        Result := CloneJSON(Obj.ItemsByIndex[0])
      else if Op = '$ifNull' then
      begin
        Arr := AggRequireArrayOperand(Op, Obj.ItemsByIndex[0]);
        if Arr.Count < 2 then
          raise ESuzuneError.Create('$ifNull expects at least two arguments');
        for I := 0 to Arr.Count - 2 do
        begin
          V := EvalAggExpr(ADoc, Arr[I]);
          if not AggValueIsNull(V) then
          begin
            Result := V;
            Exit;
          end;
        end;
        V := EvalAggExpr(ADoc, Arr[Arr.Count - 1]);
        if V = nil then
          Result := TJSONNull.Create()
        else
          Result := V;
      end
      else if Op = '$cond' then
        Result := AggEvalCond(ADoc, Obj.ItemsByIndex[0])
      else if (Op = '$eq') or (Op = '$ne') or (Op = '$gt') or
              (Op = '$gte') or (Op = '$lt') or (Op = '$lte') then
      begin
        Arr := AggRequireArrayOperand(Op, Obj.ItemsByIndex[0]);
        if Arr.Count <> 2 then
          raise ESuzuneError.Create(Op + ' expects two arguments');
        LeftV := EvalAggExpr(ADoc, Arr[0]);
        RightV := EvalAggExpr(ADoc, Arr[1]);
        if Op = '$eq' then
          Result := TJSONBoolean.Create(AggValuesEqual(LeftV, RightV))
        else if Op = '$ne' then
          Result := TJSONBoolean.Create(not AggValuesEqual(LeftV, RightV))
        else
        begin
          Cmp := CompareJSONValues(LeftV, RightV);
          if Op = '$gt' then
            B := Cmp > 0
          else if Op = '$gte' then
            B := Cmp >= 0
          else if Op = '$lt' then
            B := Cmp < 0
          else
            B := Cmp <= 0;
          Result := TJSONBoolean.Create(B);
        end;
      end
      else if (Op = '$and') or (Op = '$or') then
      begin
        Arr := AggRequireArrayOperand(Op, Obj.ItemsByIndex[0]);
        if Op = '$and' then
        begin
          B := True;
          for I := 0 to Arr.Count - 1 do
          begin
            V := EvalAggExpr(ADoc, Arr[I]);
            if not AggIsTruthy(V) then
            begin
              B := False;
              Break;
            end;
          end;
        end
        else
        begin
          B := False;
          for I := 0 to Arr.Count - 1 do
          begin
            V := EvalAggExpr(ADoc, Arr[I]);
            if AggIsTruthy(V) then
            begin
              B := True;
              Break;
            end;
          end;
        end;
        Result := TJSONBoolean.Create(B);
      end
      else if Op = '$not' then
      begin
        V := Obj.ItemsByIndex[0];
        if V is TJSONArray then
        begin
          Arr := TJSONArray(V);
          if Arr.Count <> 1 then
            raise ESuzuneError.Create('$not expects one argument');
          V := EvalAggExpr(ADoc, Arr[0]);
        end
        else
          V := EvalAggExpr(ADoc, V);
        Result := TJSONBoolean.Create(not AggIsTruthy(V));
      end
      else if Op = '$add' then
      begin
        Arr := AggRequireArrayOperand(Op, Obj.ItemsByIndex[0]);
        SumInt := 0;
        SumFloat := 0.0;
        UseFloat := False;
        for I := 0 to Arr.Count - 1 do
        begin
          V := EvalAggExpr(ADoc, Arr[I]);
          if AggValueIsNull(V) then
          begin
            Result := TJSONNull.Create();
            Exit;
          end;
          N := AggAsNumber(V, Op);
          if N.IsInteger then
          begin
            if UseFloat then
              SumFloat := SumFloat + N.AsFloat
            else
              SumInt := SumInt + N.AsInt64;
          end
          else
          begin
            if not UseFloat then
            begin
              SumFloat := SumInt;
              UseFloat := True;
            end;
            SumFloat := SumFloat + N.AsFloat;
          end;
        end;
        if UseFloat then
          Result := TJSONNumber.CreateFloat(SumFloat)
        else
          Result := TJSONNumber.CreateInt(SumInt);
      end
      else if Op = '$multiply' then
      begin
        Arr := AggRequireArrayOperand(Op, Obj.ItemsByIndex[0]);
        SumInt := 1;
        SumFloat := 1.0;
        UseFloat := False;
        for I := 0 to Arr.Count - 1 do
        begin
          V := EvalAggExpr(ADoc, Arr[I]);
          if AggValueIsNull(V) then
          begin
            Result := TJSONNull.Create();
            Exit;
          end;
          N := AggAsNumber(V, Op);
          if N.IsInteger then
          begin
            if UseFloat then
              SumFloat := SumFloat * N.AsFloat
            else
              SumInt := SumInt * N.AsInt64;
          end
          else
          begin
            if not UseFloat then
            begin
              SumFloat := SumInt;
              UseFloat := True;
            end;
            SumFloat := SumFloat * N.AsFloat;
          end;
        end;
        if UseFloat then
          Result := TJSONNumber.CreateFloat(SumFloat)
        else
          Result := TJSONNumber.CreateInt(SumInt);
      end
      else if (Op = '$subtract') or (Op = '$divide') then
      begin
        Arr := AggRequireArrayOperand(Op, Obj.ItemsByIndex[0]);
        if Arr.Count <> 2 then
          raise ESuzuneError.Create(Op + ' expects two arguments');
        LeftV := EvalAggExpr(ADoc, Arr[0]);
        RightV := EvalAggExpr(ADoc, Arr[1]);
        Result := AggArithmeticBinary(Op, LeftV, RightV);
      end
      else if Op = '$concat' then
      begin
        Arr := AggRequireArrayOperand(Op, Obj.ItemsByIndex[0]);
        S := '';
        for I := 0 to Arr.Count - 1 do
        begin
          V := EvalAggExpr(ADoc, Arr[I]);
          if AggValueIsNull(V) then
          begin
            Result := TJSONNull.Create();
            Exit;
          end;
          if not (V is TJSONString) then
            raise ESuzuneError.Create('$concat expects string arguments');
          S := S + V.AsString;
        end;
        Result := TJSONString.Create(S);
      end
      else if Op = '$size' then
      begin
        V := EvalAggExpr(ADoc, Obj.ItemsByIndex[0]);
        if AggValueIsNull(V) then
          Result := TJSONNull.Create()
        else if V is TJSONArray then
          Result := TJSONNumber.CreateInt(TJSONArray(V).Count)
        else
          raise ESuzuneError.Create('$size expects an array');
      end
      else if Op = '$arrayElemAt' then
      begin
        Arr := AggRequireArrayOperand(Op, Obj.ItemsByIndex[0]);
        if Arr.Count <> 2 then
          raise ESuzuneError.Create('$arrayElemAt expects two arguments');
        LeftV := EvalAggExpr(ADoc, Arr[0]);
        RightV := EvalAggExpr(ADoc, Arr[1]);
        if AggValueIsNull(LeftV) then
        begin
          Result := nil;
          Exit;
        end;
        if not (LeftV is TJSONArray) then
          raise ESuzuneError.Create('$arrayElemAt expects an array');
        if (RightV = nil) or (not (RightV is TJSONNumber)) or
           (not TJSONNumber(RightV).IsInteger) then
          raise ESuzuneError.Create('$arrayElemAt expects an integer index');
        Idx := TJSONNumber(RightV).AsInt64;
        if Idx < 0 then
          Idx := TJSONArray(LeftV).Count + Idx;
        if (Idx < 0) or (Idx >= TJSONArray(LeftV).Count) then
          Result := nil
        else
          Result := CloneJSON(TJSONArray(LeftV).Items[Int(Idx)]);
      end
      else
        raise ESuzuneError.Create('Unsupported aggregation expression: ' + Op);
      Exit;
    end;

    OutObj := TJSONObject.Create();
    for I := 0 to Obj.Count - 1 do
    begin
      if (Length(Obj.Names[I]) > 0) and
         (Obj.Names[I][0] = Ord('$')) then
        raise ESuzuneError.Create(
          'Invalid aggregation expression field: ' + Obj.Names[I]);
      V := EvalAggExpr(ADoc, Obj.ItemsByIndex[I]);
      if V <> nil then
        OutObj.Add(Obj.Names[I], V);
    end;
    Result := OutObj;
    Exit;
  end;

  Result := CloneJSON(AExpr);
end;

function CanonicalAggKey(AData: TJSONData): string;
var
  I: Int;
  Arr: TJSONArray;
  Obj: TJSONObject;
  Names: TStringList;
  Name, Part: string;
begin
  if AData = nil then
  begin
    Result := 'z';
    Exit;
  end;

  case AData.JSONType of
    jtNull: Result := 'z';
    jtBoolean:
      if AData.AsBoolean then
        Result := 'b1'
      else
        Result := 'b0';
    jtNumber:
      begin
        // Use the exact numeric index key so grouping equality matches
        // filter equality (including int/float equality and large integers).
        TryEncodeIndexValue(AData, Part, IndexEncodingExact);
        Result := 'n' + Part;
      end;
    jtString:
      Result := 's' + IntToStr(Length(AData.AsString)) + ':' + AData.AsString;
    jtArray:
      begin
        Arr := TJSONArray(AData);
        Result := 'a' + IntToStr(Arr.Count) + ':';
        for I := 0 to Arr.Count - 1 do
        begin
          Part := CanonicalAggKey(Arr.Items[I]);
          Result := Result + IntToStr(Length(Part)) + ':' + Part;
        end;
      end;
    jtObject:
      begin
        Obj := TJSONObject(AData);
        Names := TStringList.Create();
        for I := 0 to Obj.Count - 1 do
          Names.Add(Obj.Names[I]);
        Names.Sort();
        Result := 'o' + IntToStr(Obj.Count) + ':';
        for I := 0 to Names.Count - 1 do
        begin
          Name := Names[I];
          Part := CanonicalAggKey(Obj.Find(Name));
          Result := Result + IntToStr(Length(Name)) + ':' + Name +
            IntToStr(Length(Part)) + ':' + Part;
        end;
      end;
  else
    Result := '?';
  end;
end;

function ComputeAccumulator(const AOp: string; AExpr: TJSONData;
  ADocs: TList<TJSONObject>): TJSONData;
var
  I, J: Int;
  V, Best: TJSONData;
  N: TJSONNumber;
  SumInt: Int64;
  SumFloat: Float64;
  Count: Int64;
  UseFloat, Dup: Boolean;
  Cmp: Int;
  Arr: TJSONArray;
begin
  if AOp = '$count' then
  begin
    Result := TJSONNumber.CreateInt(ADocs.Count);
    Exit;
  end;

  if AOp = '$sum' then
  begin
    SumInt := 0;
    SumFloat := 0.0;
    UseFloat := False;
    for I := 0 to ADocs.Count - 1 do
    begin
      V := EvalAggExpr(ADocs[I], AExpr);
      if V is TJSONNumber then
      begin
        N := TJSONNumber(V);
        if N.IsInteger then
        begin
          if UseFloat then
            SumFloat := SumFloat + N.AsFloat
          else
            SumInt := SumInt + N.AsInt64;
        end
        else
        begin
          if not UseFloat then
          begin
            SumFloat := SumInt;
            UseFloat := True;
          end;
          SumFloat := SumFloat + N.AsFloat;
        end;
      end;
    end;
    if UseFloat then
      Result := TJSONNumber.CreateFloat(SumFloat)
    else
      Result := TJSONNumber.CreateInt(SumInt);
    Exit;
  end;

  if AOp = '$avg' then
  begin
    SumFloat := 0.0;
    Count := 0;
    for I := 0 to ADocs.Count - 1 do
    begin
      V := EvalAggExpr(ADocs[I], AExpr);
      if V is TJSONNumber then
      begin
        SumFloat := SumFloat + TJSONNumber(V).AsFloat;
        Inc(Count);
      end;
    end;
    if Count = 0 then
      Result := TJSONNull.Create()
    else
      Result := TJSONNumber.CreateFloat(SumFloat / Count);
    Exit;
  end;

  if (AOp = '$min') or (AOp = '$max') then
  begin
    Best := nil;
    for I := 0 to ADocs.Count - 1 do
    begin
      V := EvalAggExpr(ADocs[I], AExpr);
      if AggValueIsNull(V) then
        Continue;
      if Best = nil then
        Best := CloneJSON(V)
      else
      begin
        Cmp := CompareJSONValues(V, Best);
        if ((AOp = '$min') and (Cmp < 0)) or
           ((AOp = '$max') and (Cmp > 0)) then
          Best := CloneJSON(V);
      end;
    end;
    if Best = nil then
      Result := TJSONNull.Create()
    else
      Result := Best;
    Exit;
  end;

  if AOp = '$first' then
  begin
    if ADocs.Count = 0 then
    begin
      Result := TJSONNull.Create();
      Exit;
    end;
    V := EvalAggExpr(ADocs[0], AExpr);
    if V = nil then
      Result := TJSONNull.Create()
    else
      Result := V;
    Exit;
  end;

  if AOp = '$last' then
  begin
    if ADocs.Count = 0 then
    begin
      Result := TJSONNull.Create();
      Exit;
    end;
    V := EvalAggExpr(ADocs[ADocs.Count - 1], AExpr);
    if V = nil then
      Result := TJSONNull.Create()
    else
      Result := V;
    Exit;
  end;

  if (AOp = '$push') or (AOp = '$addToSet') then
  begin
    Arr := TJSONArray.Create();
    for I := 0 to ADocs.Count - 1 do
    begin
      V := EvalAggExpr(ADocs[I], AExpr);
      if V = nil then
        Continue;
      if AOp = '$push' then
        Arr.Add(V)
      else
      begin
        Dup := False;
        for J := 0 to Arr.Count - 1 do
          if AggValuesEqual(Arr.Items[J], V) then
          begin
            Dup := True;
            Break;
          end;
        if not Dup then
          Arr.Add(V);
      end;
    end;
    Result := Arr;
    Exit;
  end;

  raise ESuzuneError.Create('Unsupported accumulator: ' + AOp);
end;

function ExecuteAggGroup(ADocs: TList<TJSONObject>;
  ASpec: TJSONObject): TList<TJSONObject>;
var
  IdExpr, KeyVal, V: TJSONData;
  AccNames, AccOps: TStringList;
  AccExprs: TList<TJSONData>;
  GroupMap: TDictionary<string, TAggGroup>;
  Groups: TList<TAggGroup>;
  Group: TAggGroup;
  Canon: string;
  I, J: Int;
  AccSpec: TJSONObject;
  OutDoc: TJSONObject;
  AccName, AccOp: string;
begin
  IdExpr := ASpec.Find('_id');
  if IdExpr = nil then
    raise ESuzuneError.Create('$group requires an _id expression');

  AccNames := TStringList.Create();
  AccOps := TStringList.Create();
  AccExprs := TList<TJSONData>.Create();
  for I := 0 to ASpec.Count - 1 do
  begin
    AccName := ASpec.Names[I];
    if AccName = '_id' then
      Continue;
    if not (ASpec.ItemsByIndex[I] is TJSONObject) then
      raise ESuzuneError.Create('$group accumulator ' + AccName +
        ' must be an object');
    AccSpec := TJSONObject(ASpec.ItemsByIndex[I]);
    if AccSpec.Count <> 1 then
      raise ESuzuneError.Create('$group accumulator ' + AccName +
        ' must have one operator');
    AccOp := AccSpec.Names[0];
    if (Length(AccOp) = 0) or (AccOp[0] <> Ord('$')) then
      raise ESuzuneError.Create('$group accumulator ' + AccName +
        ' must use an accumulator operator');
    if (AccOp = '$sum') or (AccOp = '$avg') or (AccOp = '$min') or
       (AccOp = '$max') or (AccOp = '$first') or (AccOp = '$last') or
       (AccOp = '$push') or (AccOp = '$addToSet') or (AccOp = '$count') then
    begin
      if (AccOp = '$count') and (not (AccSpec.ItemsByIndex[0] is TJSONObject)) then
        raise ESuzuneError.Create('$count accumulator expects an empty object');
    end
    else
      raise ESuzuneError.Create('Unsupported accumulator: ' + AccOp);
    AccNames.Add(AccName);
    AccOps.Add(AccOp);
    AccExprs.Add(AccSpec.ItemsByIndex[0]);
  end;

  GroupMap := TDictionary<string, TAggGroup>.Create();
  Groups := TList<TAggGroup>.Create();
  for I := 0 to ADocs.Count - 1 do
  begin
    KeyVal := EvalAggExpr(ADocs[I], IdExpr);
    if KeyVal = nil then
      KeyVal := TJSONNull.Create();
    Canon := CanonicalAggKey(KeyVal);
    if GroupMap.TryGetValue(Canon, Group) then
      Group.Docs.Add(ADocs[I])
    else
    begin
      Group := TAggGroup.Create();
      Group.Key := KeyVal;
      Group.Docs.Add(ADocs[I]);
      GroupMap.Add(Canon, Group);
      Groups.Add(Group);
    end;
  end;

  Groups.Sort(
    function(A, B: TAggGroup): Int32
    begin
      Result := Int32(CompareJSONValues(A.Key, B.Key));
    end);

  Result := TList<TJSONObject>.Create();
  for I := 0 to Groups.Count - 1 do
  begin
    Group := Groups[I];
    OutDoc := TJSONObject.Create();
    OutDoc.Add('_id', CloneJSON(Group.Key));
    for J := 0 to AccNames.Count - 1 do
      OutDoc.Add(AccNames[J],
        ComputeAccumulator(AccOps[J], AccExprs[J], Group.Docs));
    Result.Add(OutDoc);
  end;
end;

function ExecuteAggUnwind(ADocs: TList<TJSONObject>;
  AOperand: TJSONData): TList<TJSONObject>;
var
  Obj: TJSONObject;
  Path, IndexName: string;
  Preserve: Boolean;
  V, Val, Clone: TJSONData;
  Arr: TJSONArray;
  I, J: Int;
  OutDoc: TJSONObject;
begin
  Preserve := False;
  IndexName := '';
  if AOperand is TJSONString then
    Path := AOperand.AsString
  else if AOperand is TJSONObject then
  begin
    Obj := TJSONObject(AOperand);
    V := Obj.Find('path');
    if not (V is TJSONString) then
      raise ESuzuneError.Create('$unwind requires a path');
    Path := V.AsString;
    V := Obj.Find('preserveNullAndEmptyArrays');
    if V <> nil then
    begin
      if not (V is TJSONBoolean) then
        raise ESuzuneError.Create('$unwind preserveNullAndEmptyArrays must be a boolean');
      Preserve := V.AsBoolean;
    end;
    V := Obj.Find('includeArrayIndex');
    if V <> nil then
    begin
      if not (V is TJSONString) then
        raise ESuzuneError.Create('$unwind includeArrayIndex must be a string');
      IndexName := V.AsString;
      if (IndexName = '') or (IndexName[0] = Ord('$')) then
        raise ESuzuneError.Create('$unwind includeArrayIndex must be a field name');
    end;
  end
  else
    raise ESuzuneError.Create('$unwind expects a path or an options object');

  if (Length(Path) < 2) or (Path[0] <> Ord('$')) then
    raise ESuzuneError.Create('$unwind path must start with $');
  Path := Copy(Path, 1, Length(Path) - 1);

  Result := TList<TJSONObject>.Create();
  for I := 0 to ADocs.Count - 1 do
  begin
    Val := ADocs[I].FindPath(Path);

    if Val = nil then
    begin
      if Preserve then
      begin
        Clone := CloneJSON(ADocs[I]);
        if IndexName <> '' then
          SetPath(TJSONObject(Clone), IndexName, TJSONNull.Create());
        Result.Add(TJSONObject(Clone));
      end;
      Continue;
    end;

    if Val.JSONType = jtNull then
    begin
      if Preserve then
      begin
        Clone := CloneJSON(ADocs[I]);
        if IndexName <> '' then
          SetPath(TJSONObject(Clone), IndexName, TJSONNull.Create());
        Result.Add(TJSONObject(Clone));
      end;
      Continue;
    end;

    if Val.JSONType = jtArray then
    begin
      Arr := TJSONArray(Val);
      if Arr.Count = 0 then
      begin
        if Preserve then
        begin
          Clone := CloneJSON(ADocs[I]);
          RemoveProjectionPath(Clone, Path);
          if IndexName <> '' then
            SetPath(TJSONObject(Clone), IndexName, TJSONNull.Create());
          Result.Add(TJSONObject(Clone));
        end;
        Continue;
      end;
      for J := 0 to Arr.Count - 1 do
      begin
        Clone := CloneJSON(ADocs[I]);
        SetPath(TJSONObject(Clone), Path, CloneJSON(Arr[J]));
        if IndexName <> '' then
          SetPath(TJSONObject(Clone), IndexName,
            TJSONNumber.CreateInt(J));
        Result.Add(TJSONObject(Clone));
      end;
      Continue;
    end;

    Clone := CloneJSON(ADocs[I]);
    if IndexName <> '' then
      SetPath(TJSONObject(Clone), IndexName, TJSONNull.Create());
    Result.Add(TJSONObject(Clone));
  end;
end;

function HasDollarMember(AObj: TJSONObject): Boolean;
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

function ProjFlagInclude(AValue: TJSONData): Boolean;
begin
  if AValue is TJSONBoolean then
    Result := AValue.AsBoolean
  else if AValue is TJSONNumber then
    Result := TJSONNumber(AValue).AsFloat <> 0.0
  else
    Result := False;
end;

function ProjFlagExclude(AValue: TJSONData): Boolean;
begin
  if AValue is TJSONBoolean then
    Result := not AValue.AsBoolean
  else if AValue is TJSONNumber then
    Result := TJSONNumber(AValue).AsFloat = 0.0
  else
    Result := False;
end;

procedure ValidateProjectPath(const APath: string);
var
  I, Start: Int;
  Seg: string;
begin
  if APath = '' then
    raise ESuzuneError.Create('Empty $project field path');
  if APath[0] = Ord('.') then
    raise ESuzuneError.Create('Invalid $project field path: ' + APath);
  Start := 0;
  for I := 0 to Length(APath) do
  begin
    if (I = Length(APath)) or (APath[I] = Ord('.')) then
    begin
      Seg := Copy(APath, Start, I - Start);
      if (Seg = '') or (Seg[0] = Ord('$')) then
        raise ESuzuneError.Create('Invalid $project field path: ' + APath);
      Start := I + 1;
    end;
  end;
end;

procedure CheckProjectPathCollisions(APaths: TStringList);
var
  I, J: Int;
  A, B: string;
begin
  for I := 0 to APaths.Count - 1 do
    for J := I + 1 to APaths.Count - 1 do
    begin
      A := APaths[I];
      B := APaths[J];
      if (A = B) or (Copy(B, 0, Length(A) + 1) = A + '.') or
         (Copy(A, 0, Length(B) + 1) = B + '.') then
        raise ESuzuneError.Create('$project path collision: ' + A +
          ' and ' + B);
    end;
end;

// Flatten nested $project specifications (objects without '$' keys) into
// dotted field paths. Operator expression objects stay as leaf values.
procedure FlattenProjectSpec(ASpec: TJSONObject; const APrefix: string;
  APaths: TStringList; AValues: TList<TJSONData>);
var
  I: Int;
  Name, Full: string;
  V: TJSONData;
  Obj: TJSONObject;
begin
  if ASpec.Count = 0 then
    raise ESuzuneError.Create('$project specification must not be empty');
  for I := 0 to ASpec.Count - 1 do
  begin
    Name := ASpec.Names[I];
    if (Length(Name) = 0) or (Name[0] = Ord('$')) then
      raise ESuzuneError.Create('Invalid $project field: ' + Name);
    if (APrefix <> '') and (Pos('.', Name) >= 0) then
      raise ESuzuneError.Create(
        'Dot notation is not allowed inside nested $project fields: ' + Name);
    V := ASpec.ItemsByIndex[I];
    if APrefix <> '' then
      Full := APrefix + '.' + Name
    else
      Full := Name;
    ValidateProjectPath(Full);

    if V is TJSONObject then
    begin
      Obj := TJSONObject(V);
      if HasDollarMember(Obj) then
      begin
        APaths.Add(Full);
        AValues.Add(V);
      end
      else
        FlattenProjectSpec(Obj, Full, APaths, AValues);
    end
    else
    begin
      APaths.Add(Full);
      AValues.Add(V);
    end;
  end;
end;

function ApplyAggProject(ADoc: TJSONObject;
  ASpec: TJSONObject): TJSONObject;
var
  I: Int;
  Path: string;
  V, EvalV: TJSONData;
  FlatPaths: TStringList;
  FlatValues: TList<TJSONData>;
  IncludePaths, ExcludePaths, ComputedPaths: TStringList;
  ComputedValues: TList<TJSONData>;
  IdSuppress, IdInclude, IdExprSpecified, NestedIdInclude: Boolean;
  HasInclude, HasExclude, HasComputed: Boolean;
  IdExprVal: TJSONData;
  IncDoc, OutDoc, ResultDoc: TJSONObject;
begin
  FlatPaths := TStringList.Create();
  FlatValues := TList<TJSONData>.Create();
  FlattenProjectSpec(ASpec, '', FlatPaths, FlatValues);
  CheckProjectPathCollisions(FlatPaths);

  IncludePaths := TStringList.Create();
  ExcludePaths := TStringList.Create();
  ComputedPaths := TStringList.Create();
  ComputedValues := TList<TJSONData>.Create();
  IdSuppress := False;
  IdInclude := False;
  IdExprSpecified := False;
  NestedIdInclude := False;
  HasInclude := False;
  HasExclude := False;
  HasComputed := False;
  IdExprVal := nil;

  for I := 0 to FlatPaths.Count - 1 do
  begin
    Path := FlatPaths[I];
    V := FlatValues[I];
    if Path = '_id' then
    begin
      if ProjFlagInclude(V) then
        IdInclude := True
      else if ProjFlagExclude(V) then
        IdSuppress := True
      else
      begin
        IdExprSpecified := True;
        IdExprVal := V;
      end;
      Continue;
    end;

    if Copy(Path, 0, 4) = '_id.' then
    begin
      if ProjFlagInclude(V) then
      begin
        HasInclude := True;
        NestedIdInclude := True;
        IncludePaths.Add(Path);
      end
      else if ProjFlagExclude(V) then
      begin
        HasExclude := True;
        ExcludePaths.Add(Path);
      end
      else
        raise ESuzuneError.Create(
          'Computed fields inside _id are not supported in $project');
      Continue;
    end;

    if ProjFlagInclude(V) then
    begin
      HasInclude := True;
      IncludePaths.Add(Path);
    end
    else if ProjFlagExclude(V) then
    begin
      HasExclude := True;
      ExcludePaths.Add(Path);
    end
    else
    begin
      HasComputed := True;
      ComputedPaths.Add(Path);
      ComputedValues.Add(V);
    end;
  end;

  if (IdInclude or IdExprSpecified) and NestedIdInclude then
    raise ESuzuneError.Create(
      '$project cannot combine _id and nested _id projections');
  if HasExclude and (HasInclude or HasComputed or IdInclude or
     IdExprSpecified or NestedIdInclude) then
    raise ESuzuneError.Create(
      '$project cannot mix exclusion with inclusion or computed fields');

  if HasExclude then
  begin
    ResultDoc := TJSONObject(CloneJSON(ADoc));
    for I := 0 to ExcludePaths.Count - 1 do
      RemoveProjectionPath(ResultDoc, ExcludePaths[I]);
    if IdSuppress then
      ResultDoc.Remove('_id');
    Result := ResultDoc;
    Exit;
  end;

  if (not HasInclude) and (not HasComputed) and (not IdInclude) and
     (not IdExprSpecified) and (not NestedIdInclude) then
  begin
    if IdSuppress then
    begin
      ResultDoc := TJSONObject(CloneJSON(ADoc));
      ResultDoc.Remove('_id');
      Result := ResultDoc;
      Exit;
    end;
    raise ESuzuneError.Create('$project specification must not be empty');
  end;

  IncDoc := ProjectIncludeObject(ADoc, IncludePaths);
  OutDoc := TJSONObject.Create();

  if IdExprSpecified then
  begin
    EvalV := EvalAggExpr(ADoc, IdExprVal);
    if EvalV <> nil then
      OutDoc.Add('_id', EvalV);
  end
  else if (not IdSuppress) and (not NestedIdInclude) then
  begin
    V := ADoc.Find('_id');
    if V <> nil then
      OutDoc.Add('_id', CloneJSON(V));
  end;

  while IncDoc.Count > 0 do
  begin
    Path := IncDoc.Names[0];
    OutDoc.Add(Path, IncDoc.Extract(Path));
  end;

  for I := 0 to ComputedPaths.Count - 1 do
  begin
    EvalV := EvalAggExpr(ADoc, ComputedValues[I]);
    if EvalV <> nil then
      SetPath(OutDoc, ComputedPaths[I], EvalV);
  end;

  Result := OutDoc;
end;

function ExecuteAggAddFields(ADocs: TList<TJSONObject>;
  ASpec: TJSONObject): TList<TJSONObject>;
var
  I, J: Int;
  OutDoc: TJSONObject;
  Name: string;
  V: TJSONData;
begin
  Result := TList<TJSONObject>.Create();
  for I := 0 to ADocs.Count - 1 do
  begin
    OutDoc := TJSONObject(CloneJSON(ADocs[I]));
    for J := 0 to ASpec.Count - 1 do
    begin
      Name := ASpec.Names[J];
      if (Length(Name) = 0) or (Name[0] = Ord('$')) then
        raise ESuzuneError.Create('Invalid $addFields field: ' + Name);
      if (Name = '_id') or (Copy(Name, 0, 4) = '_id.') then
        raise ESuzuneError.Create('$addFields cannot modify _id');
      V := EvalAggExpr(ADocs[I], ASpec.ItemsByIndex[J]);
      if V = nil then
        RemoveProjectionPath(OutDoc, Name)
      else
        SetPath(OutDoc, Name, V);
    end;
    Result.Add(OutDoc);
  end;
end;

function ExecuteAggUnset(ADocs: TList<TJSONObject>;
  AOperand: TJSONData): TList<TJSONObject>;
var
  Paths: TStringList;
  Arr: TJSONArray;
  I, J: Int;
  OutDoc: TJSONObject;
  Name: string;
begin
  Paths := TStringList.Create();
  if AOperand is TJSONString then
    Paths.Add(AOperand.AsString)
  else if AOperand is TJSONArray then
  begin
    Arr := TJSONArray(AOperand);
    for I := 0 to Arr.Count - 1 do
    begin
      if not (Arr[I] is TJSONString) then
        raise ESuzuneError.Create('$unset expects field path strings');
      Paths.Add(Arr[I].AsString);
    end;
  end
  else
    raise ESuzuneError.Create('$unset expects a field path or an array');

  for I := 0 to Paths.Count - 1 do
  begin
    Name := Paths[I];
    if (Length(Name) = 0) or (Name[0] = Ord('$')) then
      raise ESuzuneError.Create('Invalid $unset field path: ' + Name);
  end;

  Result := TList<TJSONObject>.Create();
  for I := 0 to ADocs.Count - 1 do
  begin
    OutDoc := TJSONObject(CloneJSON(ADocs[I]));
    for J := 0 to Paths.Count - 1 do
      RemoveProjectionPath(OutDoc, Paths[J]);
    Result.Add(OutDoc);
  end;
end;

function AggStageCountValue(AOperand: TJSONData;
  const AStage: string): Int64;
var
  N: TJSONNumber;
begin
  if not (AOperand is TJSONNumber) then
    raise ESuzuneError.Create(AStage + ' expects a non-negative integer');
  N := TJSONNumber(AOperand);
  if (not N.IsInteger) or (N.AsInt64 < 0) then
    raise ESuzuneError.Create(AStage + ' expects a non-negative integer');
  Result := N.AsInt64;
end;

procedure SortAggDocs(ADocs: TList<TJSONObject>;
  const AFields: TSortFieldArray);
begin
  ADocs.Sort(
    function(A, B: TJSONObject): Int32
    begin
      Result := CompareSortDocs(A, B, AFields);
    end);
end;

function ExecuteAggPipeline(ADocs: TList<TJSONObject>; AStages: TJSONArray;
  AStart: Int): TList<TJSONObject>;
var
  Current, NewDocs: TList<TJSONObject>;
  StageObj: TJSONObject;
  StageName: string;
  Operand: TJSONData;
  I, StageIdx: Int;
  Fields: TSortFieldArray;
  Count: Int64;
  FieldName: string;
  OutDoc, DummyDoc: TJSONObject;
begin
  Current := ADocs;
  for StageIdx := AStart to AStages.Count - 1 do
  begin
    if not (AStages[StageIdx] is TJSONObject) then
      raise ESuzuneError.Create('Every pipeline stage must be a JSON object');
    StageObj := TJSONObject(AStages[StageIdx]);
    if StageObj.Count <> 1 then
      raise ESuzuneError.Create(
        'Every pipeline stage must contain exactly one operator');
    StageName := StageObj.Names[0];
    if (Length(StageName) < 2) or (StageName[0] <> Ord('$')) then
      raise ESuzuneError.Create('Invalid pipeline stage name: ' + StageName);
    Operand := StageObj.ItemsByIndex[0];

    if StageName = '$match' then
    begin
      if not (Operand is TJSONObject) then
        raise ESuzuneError.Create('$match expects a filter object');
      NewDocs := TList<TJSONObject>.Create();
      for I := 0 to Current.Count - 1 do
        if MatchesFilter(Current[I], TJSONObject(Operand)) then
          NewDocs.Add(Current[I]);
      Current := NewDocs;
    end
    else if StageName = '$project' then
    begin
      if not (Operand is TJSONObject) then
        raise ESuzuneError.Create('$project expects a projection object');
      NewDocs := TList<TJSONObject>.Create();
      if Current.Count = 0 then
      begin
        // Validate the specification even when there are no documents.
        DummyDoc := TJSONObject.Create();
        DummyDoc := ApplyAggProject(DummyDoc, TJSONObject(Operand));
      end
      else
        for I := 0 to Current.Count - 1 do
          NewDocs.Add(ApplyAggProject(Current[I], TJSONObject(Operand)));
      Current := NewDocs;
    end
    else if (StageName = '$addFields') or (StageName = '$set') then
    begin
      if not (Operand is TJSONObject) then
        raise ESuzuneError.Create(StageName + ' expects an object');
      Current := ExecuteAggAddFields(Current, TJSONObject(Operand));
    end
    else if StageName = '$unset' then
      Current := ExecuteAggUnset(Current, Operand)
    else if StageName = '$sort' then
    begin
      if not (Operand is TJSONObject) then
        raise ESuzuneError.Create('$sort expects a sort object');
      Fields := ParseSortSpec(Operand.AsJSON());
      if Length(Fields) > 0 then
      begin
        NewDocs := TList<TJSONObject>.Create();
        for I := 0 to Current.Count - 1 do
          NewDocs.Add(Current[I]);
        SortAggDocs(NewDocs, Fields);
        Current := NewDocs;
      end;
    end
    else if StageName = '$skip' then
    begin
      Count := AggStageCountValue(Operand, '$skip');
      NewDocs := TList<TJSONObject>.Create();
      if Count < Current.Count then
        for I := Int(Count) to Current.Count - 1 do
          NewDocs.Add(Current[I]);
      Current := NewDocs;
    end
    else if StageName = '$limit' then
    begin
      Count := AggStageCountValue(Operand, '$limit');
      if Count <= 0 then
        raise ESuzuneError.Create('$limit expects a positive integer');
      NewDocs := TList<TJSONObject>.Create();
      for I := 0 to Current.Count - 1 do
      begin
        if Int64(I) >= Count then
          Break;
        NewDocs.Add(Current[I]);
      end;
      Current := NewDocs;
    end
    else if StageName = '$unwind' then
      Current := ExecuteAggUnwind(Current, Operand)
    else if StageName = '$group' then
    begin
      if not (Operand is TJSONObject) then
        raise ESuzuneError.Create('$group expects an object');
      Current := ExecuteAggGroup(Current, TJSONObject(Operand));
    end
    else if StageName = '$count' then
    begin
      if not (Operand is TJSONString) then
        raise ESuzuneError.Create('$count expects a field name string');
      FieldName := Operand.AsString;
      if (FieldName = '') or (FieldName[0] = Ord('$')) or
         (Pos('.', FieldName) >= 0) then
        raise ESuzuneError.Create('Invalid $count field name: ' + FieldName);
      NewDocs := TList<TJSONObject>.Create();
      if Current.Count > 0 then
      begin
        OutDoc := TJSONObject.Create();
        OutDoc.Add(FieldName, Int64(Current.Count));
        NewDocs.Add(OutDoc);
      end;
      Current := NewDocs;
    end
    else
      raise ESuzuneError.Create('Unsupported pipeline stage: ' + StageName);
  end;
  Result := Current;
end;

function TSuzuneCollection.Aggregate(
  const APipelineJSON: string): TSuzuneDocumentCursor;
var
  Parsed: TJSONData;
  Pipeline: TJSONArray;
  Docs, Results: TList<TJSONObject>;
  StageObj: TJSONObject;
  Filter: TJSONObject;
  Keys: TStringList;
  StartIdx, I: Int;
  Key, Raw: string;
  DocData: TJSONData;
  More: Boolean;
begin
  Parsed := GetJSON(APipelineJSON);
  if not (Parsed is TJSONArray) then
    raise ESuzuneError.Create('Aggregation pipeline must be a JSON array');
  Pipeline := TJSONArray(Parsed);
  Docs := TList<TJSONObject>.Create();
  StartIdx := 0;

  // A leading $match can use secondary indexes through the normal planner.
  if (Pipeline.Count > 0) and (Pipeline[0] is TJSONObject) then
  begin
    StageObj := TJSONObject(Pipeline[0]);
    if (StageObj.Count = 1) and (StageObj.Names[0] = '$match') and
       (StageObj.ItemsByIndex[0] is TJSONObject) then
    begin
      Filter := TJSONObject(StageObj.ItemsByIndex[0]);
      Keys := TStringList.Create();
      CollectMatchingDocs(Filter, 0, False, True, Keys, nil, Docs);
      StartIdx := 1;
    end;
  end;

  if StartIdx = 0 then
  begin
    FLastIndexUsed := '';
    More := FTree.First(Key, Raw);
    while More do
    begin
      if Key <> '' then
      begin
        DocData := GetJSON(Raw);
        if not (DocData is TJSONObject) then
          raise ESuzuneCorruptError.Create(
            'Collection document is not an object');
        Docs.Add(TJSONObject(DocData));
      end;
      More := FTree.Next(Key, Raw);
    end;
  end;

  Results := ExecuteAggPipeline(Docs, Pipeline, StartIdx);
  Result := TSuzuneDocumentCursor.Create();
  for I := 0 to Results.Count - 1 do
    Result.AddDoc(Results[I].AsJSON(), Results[I]);
end;


procedure ValidateSortJSON(const ASortJSON: string);
begin
  ParseSortSpec(ASortJSON);
end;

procedure ValidatePipeline(const APipelineJSON: string);
var
  Parsed: TJSONData;
  Pipeline: TJSONArray;
  StageData: TJSONData;
  StageObj: TJSONObject;
  StageName: string;
  Operand: TJSONData;
  StageArr: TJSONArray;
  Docs: TList<TJSONObject>;
  Dummy: TJSONObject;
  I: Int;
begin
  Parsed := GetJSON(APipelineJSON);
  if not (Parsed is TJSONArray) then
    raise ESuzuneError.Create('Aggregation pipeline must be a JSON array');
  Pipeline := TJSONArray(Parsed);
  for I := 0 to Pipeline.Count - 1 do
  begin
    StageData := Pipeline[I];
    if not (StageData is TJSONObject) then
      raise ESuzuneError.Create('Every pipeline stage must be a JSON object');
    StageObj := TJSONObject(StageData);
    if StageObj.Count <> 1 then
      raise ESuzuneError.Create(
        'Every pipeline stage must contain exactly one operator');
    StageName := StageObj.Names[0];
    if (Length(StageName) < 2) or (StageName[0] <> Ord('$')) then
      raise ESuzuneError.Create('Invalid pipeline stage name: ' + StageName);
    Operand := StageObj.ItemsByIndex[0];
    if StageName = '$match' then
    begin
      if not (Operand is TJSONObject) then
        raise ESuzuneError.Create('$match expects a filter object');
      ValidateFilter(TJSONObject(Operand));
    end;
    StageArr := TJSONArray.Create();
    StageArr.Add(CloneJSON(StageData));
    Docs := TList<TJSONObject>.Create();
    Dummy := TJSONObject.Create();
    Docs.Add(Dummy);
    ExecuteAggPipeline(Docs, StageArr, 0);
  end;
end;

end.
