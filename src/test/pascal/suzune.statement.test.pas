unit Suzune.Statement.Test;

// Tests for prepared statements: template parsing, named parameter binding,
// typed binds, reuse, explicit transactions, aggregation and error handling.

interface

uses
  SysUtils, Classes, blaise.testing,
  Suzune.Types, Suzune.Errors, Suzune.Database, Suzune.Catalog,
  Suzune.Collection, Suzune.Statement;

type
  TSuzuneStatementTest = class(TTestCase)
  private
    FPath: string;
    FWalPath: string;
    procedure DeleteDatabaseFiles();
    procedure SeedPeople(ADb: TSuzuneDatabase);
    procedure TxCreateEmpty(Conn: TSuzuneConnection);
    procedure ExpectSuzuneError(AProc: TAssertProc; const AMsg: string);
    procedure ExpectStateError(AProc: TAssertProc; const AMsg: string);
    procedure ClosedConnectionCheck(AOpenConn: TSuzuneConnection);
  protected
    procedure SetUp(); override;
    procedure TearDown(); override;
  published
    procedure TestPreparedInsertFindCountAndReuse();
    procedure TestPreparedUpdateDeleteAndTransactions();
    procedure TestPreparedAggregateAndReadOnly();
    procedure TestPreparedStatementValidation();
    procedure TestPreparedFloatPrecisionAndEdgeCases();
    procedure TestPreparedExecuteInContracts();
  end;

implementation

procedure TSuzuneStatementTest.SetUp();
begin
  FPath := GetCurrentDir() + DirectorySeparator + 'suzune_stmt_test_' +
    IntToStr(GetProcessID()) + '.db';
  FWalPath := FPath + '-wal';
  DeleteDatabaseFiles();
end;

procedure TSuzuneStatementTest.TearDown();
begin
  DeleteDatabaseFiles();
end;

procedure TSuzuneStatementTest.DeleteDatabaseFiles();
begin
  if FileExists(FPath) then
    DeleteFile(FPath);
  if FileExists(FWalPath) then
    DeleteFile(FWalPath);
end;

procedure TSuzuneStatementTest.SeedPeople(ADb: TSuzuneDatabase);
var
  Tx: TSuzuneTransaction;
  Cat: TSuzuneCatalog;
  Def: TTableDef;
  Col: TSuzuneCollection;
begin
  Tx := ADb.BeginWrite();
  try
    Cat := TSuzuneCatalog.Create(Tx);
    Def := Cat.CreateCollection('people');
    Col := TSuzuneCollection.Create(Tx, Cat, Def);
    Col.InsertOne('{"_id":"a","name":"Ada","age":31,"active":true,' +
      '"tag":"x","score":5}');
    Col.InsertOne('{"_id":"b","name":"Bob","age":20,"active":false,' +
      '"tag":"x","score":7}');
    Col.InsertOne('{"_id":"c","name":"Carol","age":45,"active":true,' +
      '"tag":"y","score":9}');
    Tx.Commit();
  finally
    Tx.Rollback();
  end;
end;

procedure TSuzuneStatementTest.ExpectSuzuneError(AProc: TAssertProc;
  const AMsg: string);
begin
  try
    AProc();
  except
    on E: ESuzuneError do
      Exit;
    on E: Exception do
    begin
      Fail(AMsg + ': expected ESuzuneError, got ' + E.ClassName +
        ': ' + E.Message);
      Exit;
    end;
  end;
  Fail(AMsg + ': expected ESuzuneError, but no exception was raised');
end;

procedure TSuzuneStatementTest.ExpectStateError(AProc: TAssertProc;
  const AMsg: string);
begin
  try
    AProc();
  except
    on E: ESuzuneStateError do
      Exit;
    on E: Exception do
    begin
      Fail(AMsg + ': expected ESuzuneStateError, got ' + E.ClassName +
        ': ' + E.Message);
      Exit;
    end;
  end;
  Fail(AMsg + ': expected ESuzuneStateError, but no exception was raised');
end;

procedure TSuzuneStatementTest.ClosedConnectionCheck(
  AOpenConn: TSuzuneConnection);
var
  ClosedConn: TSuzuneConnection;
  Stmt: TSuzunePreparedStatement;
  Tx: TSuzuneTransaction;
begin
  ClosedConn := AOpenConn.Database.OpenConnection();
  Stmt := TSuzunePreparedStatement.Create(ClosedConn, 'people', skCount,
    '{}');
  ClosedConn.Close();
  Tx := AOpenConn.BeginRead();
  try
    ExpectStateError(procedure begin Stmt.ExecuteIn(Tx); end,
      'statement on a closed connection is rejected');
  finally
    Tx.Rollback();
  end;
end;

procedure TSuzuneStatementTest.TestPreparedInsertFindCountAndReuse();
var
  Db: TSuzuneDatabase;
  Conn: TSuzuneConnection;
  Ins, FindStmt, CountStmt, FindOneStmt: TSuzunePreparedStatement;
  Res: TSuzuneStatementResult;
  Doc: string;
begin
  Db := TSuzuneDatabase.Create(FPath);
  try
    Conn := Db.OpenConnection();
    try
      // The collection is created by the first prepared insert after the
      // schema exists; seed an empty collection first.
      TxCreateEmpty(Conn);

      Ins := TSuzunePreparedStatement.Create(Conn, 'people', skInsertOne,
        '{"_id":{"$param":"id"},"name":{"$param":"name"},' +
        '"age":{"$param":"age"},"active":{"$param":"active"},' +
        '"tag":{"$param":"tag"},"score":{"$param":"score"},' +
        '"note":{"$param":"note"}}');
      try
        Ins.BindString('id', 'a').BindString('name', 'Ada').
          BindInt('age', 31).BindBool('active', True).
          BindString('tag', 'x').BindFloat('score', 5.5).BindNull('note');
        Res := Ins.Execute();
        AssertTrue('insert found', Res.Found);
        AssertEquals('insert count', Int32(1), Int32(Res.Count));
        AssertContains('inserted id in result', '"_id":"a"',
          Res.InsertedJSON);
        AssertContains('bound float value', '"score":5.5',
          Res.InsertedJSON);
        AssertContains('bound null value', '"note":null',
          Res.InsertedJSON);

        // Reuse the same prepared statement with new bindings.
        Ins.BindString('id', 'b').BindString('name', 'Bob').
          BindInt('age', 20).BindBool('active', False).
          BindString('tag', 'x').BindFloat('score', 7.25).BindNull('note');
        Res := Ins.Execute();
        AssertContains('second insert id', '"_id":"b"', Res.DocumentJSON);

        Ins.BindString('id', 'c').BindString('name', 'Carol').
          BindInt('age', 45).BindBool('active', True).
          BindString('tag', 'y').BindFloat('score', 9.5).BindNull('note');
        Res := Ins.Execute();
        AssertContains('third insert id', '"_id":"c"', Res.DocumentJSON);
      finally
        Ins := nil;
      end;

      // Find with a bound predicate and a prepared sort specification.
      FindStmt := TSuzunePreparedStatement.Create(Conn, 'people', skFind,
        '{"age":{"$gte":{"$param":"min_age"}}}', '{"age":-1}');
      try
        FindStmt.BindInt('min_age', 21);
        Res := FindStmt.Execute();
        AssertEquals('find count for min_age 21', Int32(2), Int32(Res.Count));
        AssertTrue('cursor has first doc', Res.Cursor.Next(Doc));
        AssertContains('descending sort starts with Carol', '"_id":"c"', Doc);
        AssertTrue('cursor has second doc', Res.Cursor.Next(Doc));
        AssertContains('descending sort then Ada', '"_id":"a"', Doc);
        AssertFalse('cursor exhausted', Res.Cursor.Next(Doc));

        // Rebinding reuses the parsed template; it does not mutate earlier
        // results because each execution resolves a fresh tree.
        FindStmt.BindInt('min_age', 40);
        Res := FindStmt.Execute();
        AssertEquals('find count for min_age 40', Int32(1),
          Int32(Res.Count));
        AssertTrue('single result is Carol', Res.Cursor.Next(Doc));
        AssertContains('single result id', '"_id":"c"', Doc);
      finally
        FindStmt := nil;
      end;

      // Typed binds and a $in array bound with BindJSON.
      CountStmt := TSuzunePreparedStatement.Create(Conn, 'people', skCount,
        '{"tag":{"$in":{"$param":"tags"}}}');
      try
        CountStmt.BindJSON('tags', '["x","y"]');
        Res := CountStmt.Execute();
        AssertEquals('count for tags x or y', Int32(3), Int32(Res.Count));
        CountStmt.BindJSON('tags', '["y"]');
        Res := CountStmt.Execute();
        AssertEquals('count for tag y', Int32(1), Int32(Res.Count));
      finally
        CountStmt := nil;
      end;

      // FindOne also honors the prepared sort spec.
      FindOneStmt := TSuzunePreparedStatement.Create(Conn, 'people',
        skFindOne, '{"tag":{"$param":"tag"}}', '{"age":-1}');
      try
        FindOneStmt.BindString('tag', 'x');
        Res := FindOneStmt.Execute();
        AssertTrue('findOne found', Res.Found);
        AssertContains('findOne picks highest age in tag', '"_id":"a"',
          Res.DocumentJSON);
        FindOneStmt.BindString('tag', 'missing');
        Res := FindOneStmt.Execute();
        AssertFalse('findOne missing tag', Res.Found);
        AssertEquals('findOne missing count', Int32(0), Int32(Res.Count));
      finally
        FindOneStmt := nil;
      end;

      // Missing bindings are reported at execution time.
      FindStmt := TSuzunePreparedStatement.Create(Conn, 'people', skCount,
        '{"age":{"$gt":{"$param":"age"}}}');
      try
        ExpectSuzuneError(procedure begin FindStmt.Execute(); end,
          'unbound parameter is rejected');
      finally
        FindStmt := nil;
      end;
    finally
      Conn.Close();
    end;
  finally
    Db.Close();
  end;
end;

// Local helper to create the people collection without applying statements.
procedure TSuzuneStatementTest.TxCreateEmpty(Conn: TSuzuneConnection);
var
  Tx: TSuzuneTransaction;
  Cat: TSuzuneCatalog;
begin
  Tx := Conn.BeginWrite();
  try
    Cat := TSuzuneCatalog.Create(Tx);
    Cat.CreateCollection('people');
    Tx.Commit();
  finally
    Tx.Rollback();
  end;
end;

procedure TSuzuneStatementTest.TestPreparedUpdateDeleteAndTransactions();
var
  Db: TSuzuneDatabase;
  Conn, ROConn: TSuzuneConnection;
  Upd, UpdMany, Del, Ins, FindStmt: TSuzunePreparedStatement;
  Res: TSuzuneStatementResult;
  Tx: TSuzuneTransaction;
  RO: TSuzuneConnectionOptions;
begin
  Db := TSuzuneDatabase.Create(FPath);
  try
    SeedPeople(Db);
    Conn := Db.OpenConnection();
    try
      Upd := TSuzunePreparedStatement.Create(Conn, 'people', skUpdateOne,
        '{"_id":{"$param":"id"}}', '{"$set":{"age":{"$param":"age"}}}');
      try
        Upd.BindString('id', 'a').BindInt('age', 99);
        Res := Upd.Execute();
        AssertTrue('updateOne matched', Res.Found);
        AssertEquals('updateOne count', Int32(1), Int32(Res.Count));

        FindStmt := TSuzunePreparedStatement.Create(Conn, 'people',
          skFindOne, '{"_id":"a"}');
        try
          Res := FindStmt.Execute();
          AssertContains('updated age bound and committed',
            '"age":99', Res.DocumentJSON);
        finally
          FindStmt := nil;
        end;
      finally
        Upd := nil;
      end;

      UpdMany := TSuzunePreparedStatement.Create(Conn, 'people',
        skUpdateMany, '{"tag":{"$param":"tag"}}', '{"$inc":{"age":1}}');
      try
        UpdMany.BindString('tag', 'x');
        Res := UpdMany.Execute();
        AssertEquals('updateMany count', Int32(2), Int32(Res.Count));
      finally
        UpdMany := nil;
      end;

      // ExecuteIn inside a write transaction that rolls back leaves no
      // trace, proving the statement does not commit on its own.
      Tx := Conn.BeginWrite();
      try
        Upd := TSuzunePreparedStatement.Create(Conn, 'people', skUpdateOne,
          '{"_id":{"$param":"id"}}', '{"$set":{"age":{"$param":"age"}}}');
        try
          Upd.BindString('id', 'b').BindInt('age', 77);
          Res := Upd.ExecuteIn(Tx);
          AssertTrue('update in explicit tx', Res.Found);
        finally
          Upd := nil;
        end;
        Tx.Rollback();
      finally
        Tx.Rollback();
      end;

      FindStmt := TSuzunePreparedStatement.Create(Conn, 'people',
        skFindOne, '{"_id":"b"}');
      try
        Res := FindStmt.Execute();
        AssertContains('rolled-back update not visible', '"age":21',
          Res.DocumentJSON);
      finally
        FindStmt := nil;
      end;

      Del := TSuzunePreparedStatement.Create(Conn, 'people', skDeleteOne,
        '{"_id":{"$param":"id"}}');
      try
        Del.BindString('id', 'a');
        Res := Del.Execute();
        AssertTrue('deleteOne found', Res.Found);
        AssertEquals('deleteOne count', Int32(1), Int32(Res.Count));
        Del.BindString('id', 'a');
        Res := Del.Execute();
        AssertFalse('deleteOne second time', Res.Found);
      finally
        Del := nil;
      end;

      Del := TSuzunePreparedStatement.Create(Conn, 'people', skDeleteMany,
        '{"tag":{"$param":"tag"}}');
      try
        Del.BindString('tag', 'x');
        Res := Del.Execute();
        AssertEquals('deleteMany count', Int32(1), Int32(Res.Count));
      finally
        Del := nil;
      end;

      FindStmt := TSuzunePreparedStatement.Create(Conn, 'people', skCount,
        '{}');
      try
        Res := FindStmt.Execute();
        AssertEquals('one document left', Int32(1), Int32(Res.Count));
      finally
        FindStmt := nil;
      end;
    finally
      Conn.Close();
    end;

    // A read-only connection runs prepared queries, but write statements fail
    // when Execute tries to open its write transaction.
    RO := DefaultConnectionOptions();
    RO.ReadOnly := True;
    ROConn := Db.OpenConnection(RO);
    try
      FindStmt := TSuzunePreparedStatement.Create(ROConn, 'people', skCount,
        '{}');
      try
        Res := FindStmt.Execute();
        AssertEquals('read-only query works', Int32(1), Int32(Res.Count));
      finally
        FindStmt := nil;
      end;

      Ins := TSuzunePreparedStatement.Create(ROConn, 'people', skInsertOne,
        '{"_id":"ro","x":1}');
      try
        ExpectSuzuneError(procedure begin Ins.Execute(); end,
          'read-only connection rejects a prepared mutation');
      finally
        Ins := nil;
      end;
    finally
      ROConn.Close();
    end;
  finally
    Db.Close();
  end;
end;

procedure TSuzuneStatementTest.TestPreparedAggregateAndReadOnly();
var
  Db: TSuzuneDatabase;
  Conn: TSuzuneConnection;
  Agg: TSuzunePreparedStatement;
  Res: TSuzuneStatementResult;
  Doc: string;
begin
  Db := TSuzuneDatabase.Create(FPath);
  try
    SeedPeople(Db);
    Conn := Db.OpenConnection();
    try
      Agg := TSuzunePreparedStatement.Create(Conn, 'people', skAggregate,
        '[{"$match":{"active":{"$param":"active"}}},' +
        '{"$group":{"_id":"$tag","total":{"$sum":"$score"}}},' +
        '{"$sort":{"_id":1}}]');
      try
        Agg.BindBool('active', True);
        Res := Agg.Execute();
        AssertEquals('aggregate group count', Int32(2), Int32(Res.Count));
        AssertTrue('aggregate first row', Res.Cursor.Next(Doc));
        AssertContains('aggregate first group x', '"_id":"x"', Doc);
        AssertContains('aggregate first sum x', '"total":5', Doc);
        AssertTrue('aggregate second row', Res.Cursor.Next(Doc));
        AssertContains('aggregate second group y', '"_id":"y"', Doc);
        AssertContains('aggregate second sum y', '"total":9', Doc);

        // Rebind and re-execute the parsed pipeline.
        Agg.BindBool('active', False);
        Res := Agg.Execute();
        AssertEquals('aggregate after rebind', Int32(1), Int32(Res.Count));
        AssertTrue('aggregate false row', Res.Cursor.Next(Doc));
        AssertContains('aggregate false group x', '"_id":"x"', Doc);
        AssertContains('aggregate false sum', '"total":7', Doc);
      finally
        Agg := nil;
      end;

      // A statement with a missing collection fails cleanly at execution.
      Agg := TSuzunePreparedStatement.Create(Conn, 'missing', skCount, '{}');
      try
        ExpectSuzuneError(procedure begin Agg.Execute(); end,
          'missing collection is reported');
      finally
        Agg := nil;
      end;
    finally
      Conn.Close();
    end;
  finally
    Db.Close();
  end;
end;

procedure TSuzuneStatementTest.TestPreparedFloatPrecisionAndEdgeCases();
var
  Db: TSuzuneDatabase;
  Conn: TSuzuneConnection;
  Ins, FindStmt, Agg: TSuzunePreparedStatement;
  Res: TSuzuneStatementResult;
  Doc: string;
begin
  Db := TSuzuneDatabase.Create(FPath);
  try
    Conn := Db.OpenConnection();
    try
      TxCreateEmpty(Conn);
      Ins := TSuzunePreparedStatement.Create(Conn, 'people', skInsertOne,
        '{"_id":{"$param":"id"},"v":{"$param":"v"},"n":{"$param":"n"}}');
      try
        // Precision that '%g' (6 significant digits) would corrupt.
        Ins.BindString('id', 'f1').BindFloat('v', 0.123456789).
          BindInt('n', 1);
        Res := Ins.Execute();
        AssertContains('full Float64 precision survives binding',
          '"v":0.123456789', Res.DocumentJSON);

        Ins.BindString('id', 'f2').BindFloat('v', 1.0 / 3.0).
          BindInt('n', 2);
        Res := Ins.Execute();
        AssertContains('one third keeps round-trip precision',
          '"v":0.33333333333333331', Res.DocumentJSON);

        Ins.BindString('id', 'f3').BindFloat('v', -1234567.875).
          BindInt('n', 3);
        Res := Ins.Execute();
        AssertContains('negative float survives binding',
          '"v":-1234567.875', Res.DocumentJSON);
      finally
        Ins := nil;
      end;

      FindStmt := TSuzunePreparedStatement.Create(Conn, 'people', skFindOne,
        '{"_id":"f1"}');
      try
        Res := FindStmt.Execute();
        AssertContains('stored float read back exactly',
          '"v":0.123456789', Res.DocumentJSON);
      finally
        FindStmt := nil;
      end;

      // NaN and infinity cannot be represented in JSON; binding them fails.
      Ins := TSuzunePreparedStatement.Create(Conn, 'people', skInsertOne,
        '{"_id":"nf","v":{"$param":"v"}}');
      try
        ExpectSuzuneError(procedure begin
          Ins.BindFloat('v', 1.0 / 0.0);
        end, 'binding infinity is rejected');
        ExpectSuzuneError(procedure begin
          Ins.BindFloat('v', 0.0 / 0.0);
        end, 'binding NaN is rejected');
      finally
        Ins := nil;
      end;

      // Root placeholders for filter, sort, document and pipeline.
      FindStmt := TSuzunePreparedStatement.Create(Conn, 'people', skCount,
        '{"$param":"filter"}');
      try
        FindStmt.BindJSON('filter', '{"n":{"$gte":2}}');
        Res := FindStmt.Execute();
        AssertEquals('root filter placeholder', Int32(2), Int32(Res.Count));
      finally
        FindStmt := nil;
      end;

      FindStmt := TSuzunePreparedStatement.Create(Conn, 'people', skFind,
        '{"$param":"filter"}', '{"$param":"sort"}');
      try
        FindStmt.BindJSON('filter', '{}').BindJSON('sort', '{"n":-1}');
        Res := FindStmt.Execute();
        AssertEquals('root filter and sort placeholders', Int32(3),
          Int32(Res.Count));
        AssertTrue('sorted cursor first', Res.Cursor.Next(Doc));
        AssertContains('descending n starts at f3', '"_id":"f3"', Doc);
      finally
        FindStmt := nil;
      end;

      Ins := TSuzunePreparedStatement.Create(Conn, 'people', skInsertOne,
        '{"$param":"doc"}');
      try
        Ins.BindJSON('doc', '{"_id":"rootdoc","n":9}');
        Res := Ins.Execute();
        AssertContains('root document placeholder', '"_id":"rootdoc"',
          Res.DocumentJSON);
      finally
        Ins := nil;
      end;

      Agg := TSuzunePreparedStatement.Create(Conn, 'people', skAggregate,
        '{"$param":"pipeline"}');
      try
        Agg.BindJSON('pipeline',
          '[{"$match":{"n":{"$gte":2}}},{"$count":"c"}]');
        Res := Agg.Execute();
        AssertEquals('root pipeline placeholder', Int32(1), Int32(Res.Count));
        AssertTrue('pipeline count doc', Res.Cursor.Next(Doc));
        AssertContains('pipeline count value', '"c":3', Doc);
      finally
        Agg := nil;
      end;

      // A bound filter with an invalid operator is rejected at execution.
      FindStmt := TSuzunePreparedStatement.Create(Conn, 'people', skCount,
        '{"$param":"filter"}');
      try
        FindStmt.BindJSON('filter', '{"n":{"$bogus":1}}');
        ExpectSuzuneError(procedure begin FindStmt.Execute(); end,
          'invalid bound filter is rejected at execution');
      finally
        FindStmt := nil;
      end;

      // Placeholder used twice, then ClearBindings.
      FindStmt := TSuzunePreparedStatement.Create(Conn, 'people', skCount,
        '{"$and":[{"n":{"$gte":{"$param":"x"}}},{"n":{"$lte":{"$param":"x"}}}]}');
      try
        FindStmt.BindInt('x', 2);
        Res := FindStmt.Execute();
        AssertEquals('same placeholder used twice', Int32(1),
          Int32(Res.Count));
        FindStmt.ClearBindings();
        ExpectSuzuneError(procedure begin FindStmt.Execute(); end,
          'cleared bindings are unbound');
      finally
        FindStmt := nil;
      end;
    finally
      Conn.Close();
    end;
  finally
    Db.Close();
  end;
end;

procedure TSuzuneStatementTest.TestPreparedExecuteInContracts();
var
  Db: TSuzuneDatabase;
  ConnA, ConnB, ROConn: TSuzuneConnection;
  RO: TSuzuneConnectionOptions;
  Ins, FindStmt, BadUpd: TSuzunePreparedStatement;
  Res: TSuzuneStatementResult;
  Tx: TSuzuneTransaction;
begin
  Db := TSuzuneDatabase.Create(FPath);
  try
    SeedPeople(Db);
    ConnA := Db.OpenConnection();
    ConnB := Db.OpenConnection();
    try
      // ExecuteIn inside a write transaction commits with the caller.
      Tx := ConnA.BeginWrite();
      try
        Ins := TSuzunePreparedStatement.Create(ConnA, 'people', skInsertOne,
          '{"_id":"txc","n":1}');
        try
          Res := Ins.ExecuteIn(Tx);
          AssertTrue('insert in explicit tx', Res.Found);
        finally
          Ins := nil;
        end;
        Tx.Commit();
      finally
        Tx.Rollback();
      end;

      // Query statement inside a caller's read transaction on another handle.
      Tx := ConnB.BeginRead();
      try
        FindStmt := TSuzunePreparedStatement.Create(ConnA, 'people', skCount,
          '{}');
        try
          Res := FindStmt.ExecuteIn(Tx);
          AssertEquals('query in another handle transaction', Int32(4),
            Int32(Res.Count));
        finally
          FindStmt := nil;
        end;
      finally
        Tx.Rollback();
      end;

      // A mutation must use its own connection's transaction.
      Tx := ConnB.BeginWrite();
      try
        Ins := TSuzunePreparedStatement.Create(ConnA, 'people', skInsertOne,
          '{"_id":"cross","n":1}');
        try
          ExpectStateError(procedure begin Ins.ExecuteIn(Tx); end,
            'mutation rejects a transaction from another connection');
        finally
          Ins := nil;
        end;
      finally
        Tx.Rollback();
      end;

      // ExecuteIn rejects a read-only transaction for a mutation.
      Tx := ConnA.BeginRead();
      try
        Ins := TSuzunePreparedStatement.Create(ConnA, 'people', skInsertOne,
          '{"_id":"ro","n":1}');
        try
          ExpectStateError(procedure begin Ins.ExecuteIn(Tx); end,
            'mutation rejects a read-only transaction');
        finally
          Ins := nil;
        end;
      finally
        Tx.Rollback();
      end;

      // Closed connection is rejected even with a valid transaction.
      ClosedConnectionCheck(ConnA);
    finally
      ConnB.Close();
    end;

    // Read-only connection: ExecuteIn mutation is rejected even with a
    // writable transaction from another connection.
    RO := DefaultConnectionOptions();
    RO.ReadOnly := True;
    ROConn := Db.OpenConnection(RO);
    try
      Tx := ConnA.BeginWrite();
      try
        Ins := TSuzunePreparedStatement.Create(ROConn, 'people', skInsertOne,
          '{"_id":"x","n":1}');
        try
          ExpectStateError(procedure begin Ins.ExecuteIn(Tx); end,
            'mutation on a read-only connection is rejected');
        finally
          Ins := nil;
        end;
      finally
        Tx.Rollback();
      end;
    finally
      ROConn.Close();
    end;

    // Invalid update/sort templates are rejected at prepare time; bound
    // invalid updates are rejected at execution even with no match.
    ExpectSuzuneError(procedure begin
      TSuzunePreparedStatement.Create(ConnA, 'people', skUpdateOne,
        '{"_id":"missing"}', '{"$bogus":1}');
    end, 'invalid update template is rejected at prepare');
    ExpectSuzuneError(procedure begin
      TSuzunePreparedStatement.Create(ConnA, 'people', skFind, '{}',
        '{"v":2}');
    end, 'invalid sort template is rejected at prepare');

    BadUpd := TSuzunePreparedStatement.Create(ConnA, 'people', skUpdateOne,
      '{"$param":"filter"}', '{"$param":"update"}');
    try
      BadUpd.BindJSON('filter', '{"_id":"missing"}').
        BindJSON('update', '{"$bogus":1}');
      ExpectSuzuneError(procedure begin BadUpd.Execute(); end,
        'invalid bound update is rejected even with no match');
    finally
      BadUpd := nil;
    end;
  finally
    ConnA.Close();
    Db.Close();
  end;
end;

procedure TSuzuneStatementTest.TestPreparedStatementValidation();
var
  Db: TSuzuneDatabase;
  Conn: TSuzuneConnection;
  Stmt: TSuzunePreparedStatement;
begin
  Db := TSuzuneDatabase.Create(FPath);
  try
    Conn := Db.OpenConnection();
    try
      ExpectSuzuneError(procedure begin
        TSuzunePreparedStatement.Create(Conn, 'people', skFind,
          '{"age":');
      end, 'malformed template JSON is rejected');

      ExpectSuzuneError(procedure begin
        TSuzunePreparedStatement.Create(Conn, 'people', skFind,
          '{"age":{"$param":"x","extra":1}}');
      end, 'malformed $param placeholder is rejected');

      ExpectSuzuneError(procedure begin
        TSuzunePreparedStatement.Create(Conn, 'people', skFind,
          '{"age":{"$bogus":1}}');
      end, 'invalid no-parameter filter is rejected at prepare time');

      ExpectSuzuneError(procedure begin
        TSuzunePreparedStatement.Create(Conn, 'people', skFind, '[1,2]');
      end, 'filter root must be an object');

      ExpectSuzuneError(procedure begin
        TSuzunePreparedStatement.Create(Conn, 'people', skUpdateOne,
          '{"_id":"a"}');
      end, 'update statement requires an update template');

      ExpectSuzuneError(procedure begin
        TSuzunePreparedStatement.Create(Conn, 'people', skInsertOne,
          '{"_id":"a"}', '{"x":1}');
      end, 'insert statement rejects a second template');

      ExpectSuzuneError(procedure begin
        TSuzunePreparedStatement.Create(Conn, 'people', skAggregate, '{}');
      end, 'aggregate pipeline root must be an array');

      Stmt := TSuzunePreparedStatement.Create(Conn, 'people', skCount,
        '{"age":{"$param":"age"}}');
      try
        ExpectSuzuneError(procedure begin Stmt.BindJSON('age', '{bad'); end,
          'malformed bound JSON is rejected');
        ExpectSuzuneError(procedure begin Stmt.Execute(); end,
          'unbound parameter prevents execution');
      finally
        Stmt := nil;
      end;
    finally
      Conn.Close();
    end;
  finally
    Db.Close();
  end;
end;

initialization
  RegisterTest(TSuzuneStatementTest);

end.
