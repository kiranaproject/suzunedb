unit Suzune.Statement;

// Suzune.Statement
// ================
// Prepared document statements.
//
// A prepared statement parses its JSON template once at construction time and
// can then be executed repeatedly with different bound parameter values. The
// template uses a single reserved placeholder object:
//
//   {"$param": "name"}
//
// Anywhere a JSON value is expected (including the root value), that object
// stands for the value bound to "name". Bind values with BindJSON or the typed
// Bind* methods before executing. BindJSON parses its text at bind time; each
// execution resolves and clones a fresh tree, so operator documents and
// documents are never shared between executions.
//
// Example:
//
//   Stmt := TSuzunePreparedStatement.Create(Conn, 'people', skFind,
//     '{"age": {"$gte": {"$param": "min_age"}}}', '{"age": -1}');
//   Stmt.BindInt('min_age', 21);
//   Res := Stmt.Execute();
//
// Statement kinds and their templates:
//
//   skFind          filter template; optional second template = sort spec
//   skFindOne       filter template; optional second template = sort spec
//   skCount         filter template
//   skInsertOne     document template
//   skUpdateOne     filter template; second template = update document
//   skUpdateMany    filter template; second template = update document
//   skDeleteOne     filter template
//   skDeleteMany    filter template
//   skAggregate     pipeline template (JSON array)
//
// ExecuteIn runs inside a caller-supplied transaction on the same database.
// A mutation requires a writable transaction and a writable connection, and
// must use a transaction on the statement's own connection; a read query may
// use a transaction from any connection handle on the same environment.
// Execute opens a new transaction on the statement's connection (a read for
// queries, a write for mutations), commits it on success, and rolls it back on
// failure. A read-only connection can therefore execute query statements but
// rejects mutations. Result cursors are materialized during execution, so they
// remain readable after Execute returns and commits.

interface

uses
  SysUtils, Math, Generics.Collections, Json.Types, Json.Reader,
  Suzune.Errors, Suzune.Database, Suzune.Catalog, Suzune.Collection,
  Suzune.Filter;

type
  TSuzuneStatementKind = (
    skFind,
    skFindOne,
    skCount,
    skInsertOne,
    skUpdateOne,
    skUpdateMany,
    skDeleteOne,
    skDeleteMany,
    skAggregate
  );

  // Outcome of one execution. Which fields are populated depends on the
  // statement kind:
  //   skFind, skAggregate  Cursor (materialized) and Count; Found = Count > 0
  //   skFindOne            Found and DocumentJSON (when Found), Count = 0/1
  //   skCount              Count and Found = Count > 0
  //   skInsertOne          DocumentJSON (stored document, including _id),
  //                        Count = 1, Found = True
  //   skUpdateOne/DeleteOne Found and Count = 0/1
  //   skUpdateMany/DeleteMany Count and Found = Count > 0
  TSuzuneStatementResult = class
  private
    FCursor: TSuzuneDocumentCursor;
    FCount: Int;
    FFound: Boolean;
    FDocumentJSON: string;
    FInsertedJSON: string;
  public
    constructor Create();
    property Cursor: TSuzuneDocumentCursor read FCursor write FCursor;
    property Count: Int read FCount write FCount;
    property Found: Boolean read FFound write FFound;
    property DocumentJSON: string read FDocumentJSON write FDocumentJSON;
    // Alias of DocumentJSON for skInsertOne, kept for callers that prefer
    // the explicit name.
    property InsertedJSON: string read FInsertedJSON write FInsertedJSON;
  end;

  TSuzunePreparedStatement = class
  private
    FConnection: TSuzuneConnection;
    FDatabase: TSuzuneDatabase;
    FCollectionName: string;
    FKind: TSuzuneStatementKind;
    FTemplate: TJSONData;
    FSecondTemplate: TJSONData;
    FParams: TDictionary<string, TJSONData>;

    procedure ValidatePlaceholders(AData: TJSONData);
    procedure ValidateRootShape(AKind: TSuzuneStatementKind;
      AIsSecond: Boolean);
    function IsParamPlaceholder(AData: TJSONData;
      out AName: string): Boolean;
    function HasPlaceholders(AData: TJSONData): Boolean;
    function IsRootPlaceholder(AData: TJSONData): Boolean;
    function ResolveData(AData: TJSONData): TJSONData;
    function ResolveFilterJSON(): string;
    function ResolveUpdateJSON(): string;
    function ResolveSortJSON(): string;
    function ResolveDocumentJSON(): string;
    function ResolvePipelineJSON(): string;
    function OpenCollection(ATx: TSuzuneTransaction): TSuzuneCollection;
    procedure SetParam(const AName: string; AValue: TJSONData);
  public
    constructor Create(AConnection: TSuzuneConnection;
      const ACollection: string; AKind: TSuzuneStatementKind;
      const ATemplateJSON: string;
      const ASecondTemplateJSON: string = '');
    destructor Destroy(); override;

    // Bind a parameter. BindJSON parses AValueJSON as one JSON value; the
    // typed helpers construct the corresponding JSON node. Binding the same
    // name again replaces the previous value.
    function BindJSON(const AName, AValueJSON: string):
      TSuzunePreparedStatement;
    function BindString(const AName, AValue: string):
      TSuzunePreparedStatement;
    function BindInt(const AName: string; AValue: Int64):
      TSuzunePreparedStatement;
    function BindFloat(const AName: string; AValue: Float64):
      TSuzunePreparedStatement;
    function BindBool(const AName: string; AValue: Boolean):
      TSuzunePreparedStatement;
    function BindNull(const AName: string): TSuzunePreparedStatement;
    procedure ClearBindings();

    // Execute inside an existing transaction. The caller owns commit/rollback.
    function ExecuteIn(ATx: TSuzuneTransaction): TSuzuneStatementResult;

    // Execute in a transaction owned by this call. Query kinds use a read
    // transaction; mutation kinds use a write transaction.
    function Execute(): TSuzuneStatementResult;

    property Connection: TSuzuneConnection read FConnection;
    property CollectionName: string read FCollectionName;
    property Kind: TSuzuneStatementKind read FKind;
  end;

implementation

function IsWriteKind(AKind: TSuzuneStatementKind): Boolean;
begin
  Result := AKind in [skInsertOne, skUpdateOne, skUpdateMany,
    skDeleteOne, skDeleteMany];
end;

function KindName(AKind: TSuzuneStatementKind): string;
begin
  case AKind of
    skFind: Result := 'find';
    skFindOne: Result := 'findOne';
    skCount: Result := 'count';
    skInsertOne: Result := 'insertOne';
    skUpdateOne: Result := 'updateOne';
    skUpdateMany: Result := 'updateMany';
    skDeleteOne: Result := 'deleteOne';
    skDeleteMany: Result := 'deleteMany';
    skAggregate: Result := 'aggregate';
  else
    Result := 'unknown';
  end;
end;

{ ---- TSuzuneStatementResult ---------------------------------------------- }

constructor TSuzuneStatementResult.Create();
begin
  inherited Create();
  FCursor := nil;
  FCount := 0;
  FFound := False;
  FDocumentJSON := '';
  FInsertedJSON := '';
end;

{ ---- TSuzunePreparedStatement -------------------------------------------- }

constructor TSuzunePreparedStatement.Create(AConnection: TSuzuneConnection;
  const ACollection: string; AKind: TSuzuneStatementKind;
  const ATemplateJSON: string; const ASecondTemplateJSON: string = '');
begin
  inherited Create();
  if AConnection = nil then
    raise ESuzuneError.Create('Prepared statement requires a connection');
  if (AConnection.Database = nil) or AConnection.Closed then
    raise ESuzuneStateError.Create('Connection is closed');
  if Trim(ACollection) = '' then
    raise ESuzuneError.Create('Collection name must not be empty');
  FConnection := AConnection;
  FDatabase := AConnection.Database;
  FCollectionName := ACollection;
  FKind := AKind;
  FParams := TDictionary<string, TJSONData>.Create();

  try
    FTemplate := GetJSON(ATemplateJSON);
  except
    on E: Exception do
      raise ESuzuneError.Create('Invalid statement template: ' + E.Message);
  end;
  ValidatePlaceholders(FTemplate);

  if Trim(ASecondTemplateJSON) <> '' then
  begin
    try
      FSecondTemplate := GetJSON(ASecondTemplateJSON);
    except
      on E: Exception do
        raise ESuzuneError.Create('Invalid second statement template: ' +
          E.Message);
    end;
    ValidatePlaceholders(FSecondTemplate);
  end
  else
    FSecondTemplate := nil;

  ValidateRootShape(FKind, False);
  if FSecondTemplate <> nil then
    ValidateRootShape(FKind, True);
  if (FKind in [skUpdateOne, skUpdateMany]) and (FSecondTemplate = nil) then
    raise ESuzuneError.Create('An update statement requires an update template');
  if (not (FKind in [skFind, skFindOne, skUpdateOne, skUpdateMany])) and
     (FSecondTemplate <> nil) then
    raise ESuzuneError.Create('Statement kind ' + KindName(FKind) +
      ' does not take a second template');

  // When no parameters are present the template can be validated now; with
  // parameters the final shape is only known after binding. Root placeholders
  // are resolved before the corresponding check.
  if (FKind in [skFind, skFindOne, skCount, skUpdateOne, skUpdateMany,
      skDeleteOne, skDeleteMany]) and
     (not HasPlaceholders(FTemplate)) and (not IsRootPlaceholder(FTemplate)) then
    ValidateFilter(TJSONObject(FTemplate));
  if (FKind in [skFind, skFindOne]) and (FSecondTemplate <> nil) and
     (not HasPlaceholders(FSecondTemplate)) and
     (not IsRootPlaceholder(FSecondTemplate)) then
    ValidateSortJSON(FSecondTemplate.AsJSON());
  if (FKind in [skUpdateOne, skUpdateMany]) and
     (not HasPlaceholders(FSecondTemplate)) and
     (not IsRootPlaceholder(FSecondTemplate)) then
    ValidateUpdate(TJSONObject(FSecondTemplate));
  if (FKind = skAggregate) and (not HasPlaceholders(FTemplate)) and
     (not IsRootPlaceholder(FTemplate)) then
    ValidatePipeline(FTemplate.AsJSON());
end;

destructor TSuzunePreparedStatement.Destroy();
begin
  FParams := nil;
  FTemplate := nil;
  FSecondTemplate := nil;
  inherited Destroy();
end;

procedure TSuzunePreparedStatement.ValidatePlaceholders(AData: TJSONData);
var
  Obj: TJSONObject;
  Arr: TJSONArray;
  I: Int;
  V: TJSONData;
  Name: string;
begin
  if AData = nil then Exit;
  if AData is TJSONObject then
  begin
    Obj := TJSONObject(AData);
    if Obj.Contains('$param') then
    begin
      V := Obj.Find('$param');
      if (Obj.Count <> 1) or (not (V is TJSONString)) or
         (Trim(TJSONString(V).Value) = '') then
        raise ESuzuneError.Create(
          'A $param placeholder must be an object with the single member ' +
          '"$param" holding a non-empty parameter name');
      Exit;
    end;
    for I := 0 to Obj.Count - 1 do
      ValidatePlaceholders(Obj.ItemsByIndex[I]);
    Exit;
  end;
  if AData is TJSONArray then
  begin
    Arr := TJSONArray(AData);
    for I := 0 to Arr.Count - 1 do
      ValidatePlaceholders(Arr.Items[I]);
  end;
end;

procedure TSuzunePreparedStatement.ValidateRootShape(AKind: TSuzuneStatementKind;
  AIsSecond: Boolean);
var
  Data: TJSONData;
  What: string;
  Name: string;
begin
  if AIsSecond then
  begin
    Data := FSecondTemplate;
    What := 'second template';
  end
  else
  begin
    Data := FTemplate;
    What := 'template';
  end;

  // A placeholder may stand for the whole value (a filter, document, update,
  // sort or pipeline). Its shape is checked after binding.
  if IsParamPlaceholder(Data, Name) then
    Exit;

  if AKind in [skFind, skFindOne] then
  begin
    if AIsSecond then
    begin
      if not (Data is TJSONObject) then
        raise ESuzuneError.Create('Sort ' + What + ' must be a JSON object');
    end
    else if not (Data is TJSONObject) then
      raise ESuzuneError.Create('Filter ' + What + ' must be a JSON object');
    Exit;
  end;

  if (AKind in [skCount, skUpdateOne, skUpdateMany, skDeleteOne,
      skDeleteMany]) and (not AIsSecond) then
  begin
    if not (Data is TJSONObject) then
      raise ESuzuneError.Create('Filter ' + What + ' must be a JSON object');
    Exit;
  end;

  if AKind in [skUpdateOne, skUpdateMany] then
  begin
    if not (Data is TJSONObject) then
      raise ESuzuneError.Create('Update ' + What +
        ' must be a JSON object');
    Exit;
  end;

  if AKind = skInsertOne then
  begin
    if not (Data is TJSONObject) then
      raise ESuzuneError.Create('Document ' + What + ' must be a JSON object');
    Exit;
  end;

  if AKind = skAggregate then
  begin
    if not (Data is TJSONArray) then
      raise ESuzuneError.Create('Pipeline ' + What +
        ' must be a JSON array');
    Exit;
  end;
end;

function TSuzunePreparedStatement.IsParamPlaceholder(AData: TJSONData;
  out AName: string): Boolean;
var
  Obj: TJSONObject;
  V: TJSONData;
begin
  Result := False;
  AName := '';
  if not (AData is TJSONObject) then Exit;
  Obj := TJSONObject(AData);
  if Obj.Count <> 1 then Exit;
  if Obj.Names[0] <> '$param' then Exit;
  V := Obj.ItemsByIndex[0];
  if not (V is TJSONString) then Exit;
  AName := Trim(TJSONString(V).Value);
  Result := AName <> '';
end;

function TSuzunePreparedStatement.IsRootPlaceholder(AData: TJSONData): Boolean;
var
  Name: string;
begin
  Result := IsParamPlaceholder(AData, Name);
end;

function TSuzunePreparedStatement.HasPlaceholders(AData: TJSONData): Boolean;
var
  Obj: TJSONObject;
  Arr: TJSONArray;
  I: Int;
begin
  Result := False;
  if AData = nil then Exit;
  if AData is TJSONObject then
  begin
    Obj := TJSONObject(AData);
    if Obj.Contains('$param') then
    begin
      Result := True;
      Exit;
    end;
    for I := 0 to Obj.Count - 1 do
      if HasPlaceholders(Obj.ItemsByIndex[I]) then
      begin
        Result := True;
        Exit;
      end;
    Exit;
  end;
  if AData is TJSONArray then
  begin
    Arr := TJSONArray(AData);
    for I := 0 to Arr.Count - 1 do
      if HasPlaceholders(Arr.Items[I]) then
      begin
        Result := True;
        Exit;
      end;
  end;
end;

function TSuzunePreparedStatement.ResolveData(AData: TJSONData): TJSONData;
var
  Name: string;
  Bound: TJSONData;
  Obj: TJSONObject;
  Arr: TJSONArray;
  NewObj: TJSONObject;
  NewArr: TJSONArray;
  I: Int;
begin
  if IsParamPlaceholder(AData, Name) then
  begin
    if not FParams.TryGetValue(Name, Bound) then
      raise ESuzuneError.Create('Unbound statement parameter: ' + Name);
    // Clone the bound value so the statement never hands the same JSON
    // object to two executions or to collection code that may retain it.
    Result := GetJSON(Bound.AsJSON());
    Exit;
  end;

  if AData is TJSONObject then
  begin
    Obj := TJSONObject(AData);
    NewObj := TJSONObject.Create();
    for I := 0 to Obj.Count - 1 do
      NewObj.Add(Obj.Names[I], ResolveData(Obj.ItemsByIndex[I]));
    Result := NewObj;
    Exit;
  end;

  if AData is TJSONArray then
  begin
    Arr := TJSONArray(AData);
    NewArr := TJSONArray.Create();
    for I := 0 to Arr.Count - 1 do
      NewArr.Add(ResolveData(Arr.Items[I]));
    Result := NewArr;
    Exit;
  end;

  Result := GetJSON(AData.AsJSON());
end;

function TSuzunePreparedStatement.ResolveFilterJSON(): string;
var
  Data: TJSONData;
  Obj: TJSONObject;
begin
  Data := ResolveData(FTemplate);
  if not (Data is TJSONObject) then
    raise ESuzuneError.Create('Bound filter must be a JSON object');
  Obj := TJSONObject(Data);
  ValidateFilter(Obj);
  Result := Obj.AsJSON();
end;

function TSuzunePreparedStatement.ResolveUpdateJSON(): string;
var
  Data: TJSONData;
  Obj: TJSONObject;
begin
  Data := ResolveData(FSecondTemplate);
  if not (Data is TJSONObject) then
    raise ESuzuneError.Create('Bound update must be a JSON object');
  Obj := TJSONObject(Data);
  ValidateUpdate(Obj);
  Result := Obj.AsJSON();
end;

function TSuzunePreparedStatement.ResolveSortJSON(): string;
var
  Data: TJSONData;
begin
  if FSecondTemplate = nil then
  begin
    Result := '';
    Exit;
  end;
  Data := ResolveData(FSecondTemplate);
  if not (Data is TJSONObject) then
    raise ESuzuneError.Create('Bound sort specification must be a JSON object');
  ValidateSortJSON(Data.AsJSON());
  Result := Data.AsJSON();
end;

function TSuzunePreparedStatement.ResolveDocumentJSON(): string;
var
  Data: TJSONData;
begin
  Data := ResolveData(FTemplate);
  if not (Data is TJSONObject) then
    raise ESuzuneError.Create('Bound document must be a JSON object');
  Result := Data.AsJSON();
end;

function TSuzunePreparedStatement.ResolvePipelineJSON(): string;
var
  Data: TJSONData;
begin
  Data := ResolveData(FTemplate);
  if not (Data is TJSONArray) then
    raise ESuzuneError.Create('Bound aggregation pipeline must be a JSON array');
  ValidatePipeline(Data.AsJSON());
  Result := Data.AsJSON();
end;

function TSuzunePreparedStatement.OpenCollection(
  ATx: TSuzuneTransaction): TSuzuneCollection;
var
  Cat: TSuzuneCatalog;
  Def: TTableDef;
begin
  Cat := TSuzuneCatalog.Create(ATx);
  if not Cat.FindCollection(FCollectionName, Def) then
    raise ESuzuneError.Create('Collection not found: ' + FCollectionName);
  Result := TSuzuneCollection.Create(ATx, Cat, Def);
end;

procedure TSuzunePreparedStatement.SetParam(const AName: string;
  AValue: TJSONData);
var
  Key: string;
begin
  Key := Trim(AName);
  if Key = '' then
    raise ESuzuneError.Create('Parameter name must not be empty');
  if FParams.ContainsKey(Key) then
    FParams.Remove(Key);
  FParams.Add(Key, AValue);
end;

function TSuzunePreparedStatement.BindJSON(const AName, AValueJSON: string):
  TSuzunePreparedStatement;
var
  Value: TJSONData;
begin
  if Trim(AName) = '' then
    raise ESuzuneError.Create('Parameter name must not be empty');
  try
    Value := GetJSON(AValueJSON);
  except
    on E: Exception do
      raise ESuzuneError.Create('Invalid JSON for parameter "' + AName +
        '": ' + E.Message);
  end;
  SetParam(AName, Value);
  Result := Self;
end;

function TSuzunePreparedStatement.BindString(const AName, AValue: string):
  TSuzunePreparedStatement;
begin
  SetParam(AName, TJSONString.Create(AValue));
  Result := Self;
end;

function TSuzunePreparedStatement.BindInt(const AName: string;
  AValue: Int64): TSuzunePreparedStatement;
begin
  SetParam(AName, TJSONNumber.CreateInt(AValue));
  Result := Self;
end;

function TSuzunePreparedStatement.BindFloat(const AName: string;
  AValue: Float64): TSuzunePreparedStatement;
begin
  // TJSONNumber.CreateFloat formats with '%g' (6 significant digits), which
  // would silently round the bound value. Build the node from a round-trip
  // lexeme instead so the stored value matches the Float64 bit pattern.
  // Non-finite values have no JSON literal form; reject them explicitly
  // rather than writing "inf"/"nan" that would not parse back.
  if IsNaN(AValue) or IsInfinite(AValue) then
    raise ESuzuneError.Create(
      'Cannot bind a non-finite Float64 value: ' + AName);
  SetParam(AName, TJSONNumber.CreateText(Format('%.17g', [AValue]), False));
  Result := Self;
end;

function TSuzunePreparedStatement.BindBool(const AName: string;
  AValue: Boolean): TSuzunePreparedStatement;
begin
  SetParam(AName, TJSONBoolean.Create(AValue));
  Result := Self;
end;

function TSuzunePreparedStatement.BindNull(const AName: string):
  TSuzunePreparedStatement;
begin
  SetParam(AName, TJSONNull.Create());
  Result := Self;
end;

procedure TSuzunePreparedStatement.ClearBindings();
begin
  FParams.Clear();
end;

function TSuzunePreparedStatement.ExecuteIn(
  ATx: TSuzuneTransaction): TSuzuneStatementResult;
var
  FilterJSON, UpdateJSON, SortJSON, DocJSON, PipelineJSON, StoredJSON: string;
  Col: TSuzuneCollection;
  Cursor: TSuzuneDocumentCursor;
  Res: TSuzuneStatementResult;
  Found: Boolean;
  N: Int;
begin
  if ATx = nil then
    raise ESuzuneStateError.Create('A transaction is required');
  if not ATx.Active then
    raise ESuzuneStateError.Create('Transaction is not active');
  if FConnection = nil then
    raise ESuzuneStateError.Create('Connection is closed');
  if FConnection.Closed then
    raise ESuzuneStateError.Create('Connection is closed');
  if ATx.Database <> FDatabase then
    raise ESuzuneStateError.Create(
      'Statement and transaction belong to different databases');
  if IsWriteKind(FKind) and ATx.ReadOnly then
    raise ESuzuneStateError.Create(
      'Mutation statement requires a writable transaction');
  if IsWriteKind(FKind) and FConnection.ReadOnly then
    raise ESuzuneStateError.Create(
      'Mutation statement requires a writable connection');
  // A transaction from a different connection handle on the same environment
  // is allowed for queries, but a mutation must not bypass its own
  // connection's read-only setting.
  if (ATx.Connection <> nil) and (ATx.Connection <> FConnection) and
     IsWriteKind(FKind) then
    raise ESuzuneStateError.Create(
      'Mutation statement must run in a transaction on its own connection');

  Col := OpenCollection(ATx);
  Res := TSuzuneStatementResult.Create();

  case FKind of
    skFind:
    begin
      FilterJSON := ResolveFilterJSON();
      SortJSON := ResolveSortJSON();
      Cursor := Col.Find(FilterJSON);
      if SortJSON <> '' then
        Cursor := Cursor.Sort(SortJSON);
      Res.Cursor := Cursor;
      Res.Count := Cursor.Count();
      Res.Found := Res.Count > 0;
    end;
    skFindOne:
    begin
      FilterJSON := ResolveFilterJSON();
      SortJSON := ResolveSortJSON();
      if SortJSON = '' then
      begin
        Found := Col.FindOne(FilterJSON, DocJSON);
        Res.Found := Found;
        if Found then
          Res.DocumentJSON := DocJSON;
      end
      else
      begin
        Cursor := Col.Find(FilterJSON).Sort(SortJSON);
        if Cursor.Next(DocJSON) then
        begin
          Res.Found := True;
          Res.DocumentJSON := DocJSON;
        end;
      end;
      if Res.Found then
        Res.Count := 1;
    end;
    skCount:
    begin
      FilterJSON := ResolveFilterJSON();
      N := Col.Count(FilterJSON);
      Res.Count := N;
      Res.Found := N > 0;
    end;
    skInsertOne:
    begin
      DocJSON := ResolveDocumentJSON();
      StoredJSON := Col.InsertOne(DocJSON);
      Res.DocumentJSON := StoredJSON;
      Res.InsertedJSON := StoredJSON;
      Res.Count := 1;
      Res.Found := True;
    end;
    skUpdateOne:
    begin
      FilterJSON := ResolveFilterJSON();
      UpdateJSON := ResolveUpdateJSON();
      Found := Col.UpdateOne(FilterJSON, UpdateJSON);
      Res.Found := Found;
      if Found then
        Res.Count := 1;
    end;
    skUpdateMany:
    begin
      FilterJSON := ResolveFilterJSON();
      UpdateJSON := ResolveUpdateJSON();
      N := Col.UpdateMany(FilterJSON, UpdateJSON);
      Res.Count := N;
      Res.Found := N > 0;
    end;
    skDeleteOne:
    begin
      FilterJSON := ResolveFilterJSON();
      Found := Col.DeleteOne(FilterJSON);
      Res.Found := Found;
      if Found then
        Res.Count := 1;
    end;
    skDeleteMany:
    begin
      FilterJSON := ResolveFilterJSON();
      N := Col.DeleteMany(FilterJSON);
      Res.Count := N;
      Res.Found := N > 0;
    end;
    skAggregate:
    begin
      PipelineJSON := ResolvePipelineJSON();
      Res.Cursor := Col.Aggregate(PipelineJSON);
      Res.Count := Res.Cursor.Count();
      Res.Found := Res.Count > 0;
    end;
  else
    raise ESuzuneError.Create('Unsupported statement kind');
  end;
  Result := Res;
end;

function TSuzunePreparedStatement.Execute(): TSuzuneStatementResult;
var
  Tx: TSuzuneTransaction;
begin
  if (FConnection = nil) or FConnection.Closed then
    raise ESuzuneStateError.Create('Connection is closed');
  if IsWriteKind(FKind) then
    Tx := FConnection.BeginWrite()
  else
    Tx := FConnection.BeginRead();
  try
    Result := ExecuteIn(Tx);
    Tx.Commit();
  finally
    Tx.Rollback();
  end;
end;

end.
