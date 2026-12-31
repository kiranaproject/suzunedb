unit Suzune.Table.Test;

// Tests for record encoding, the catalog and the row table API.

interface

uses
  SysUtils, blaise.testing,
  Suzune.Types, Suzune.Errors, Suzune.Page, Suzune.Database, Suzune.BTree,
  Suzune.Record, Suzune.Catalog, Suzune.Table;

type
  TSuzuneTableTest = class(TTestCase)
  private
    FPath: string;
    FWalPath: string;
    procedure DeleteDatabaseFiles();
  protected
    procedure SetUp(); override;
    procedure TearDown(); override;
  published
    procedure TestRecordEncoding();
    procedure TestCatalogAndTableCRUD();
    procedure TestTableRootSurvivesSplit();
    procedure TestCatalogRootSurvivesManyTables();
  end;

implementation

procedure TSuzuneTableTest.SetUp();
begin
  FPath := GetCurrentDir() + DirectorySeparator + 'suzune_table_test_' +
    IntToStr(GetProcessID()) + '.db';
  FWalPath := FPath + '-wal';
  DeleteDatabaseFiles();
end;

procedure TSuzuneTableTest.TearDown();
begin
  DeleteDatabaseFiles();
end;

procedure TSuzuneTableTest.DeleteDatabaseFiles();
begin
  if FileExists(FPath) then
    DeleteFile(FPath);
  if FileExists(FWalPath) then
    DeleteFile(FWalPath);
end;

function MakeColumns(): TColumnDefArray;
begin
  SetLength(Result, 2);
  Result[0].Name := 'name';
  Result[0].Kind := vkText;
  Result[0].PrimaryKey := False;
  Result[1].Name := 'age';
  Result[1].Kind := vkInt;
  Result[1].PrimaryKey := False;
end;

function MakeRow(const AName: string; AAge: Int64): TValueArray;
begin
  SetLength(Result, 2);
  Result[0] := TextValue(AName);
  Result[1] := IntValue(AAge);
end;

procedure TSuzuneTableTest.TestRecordEncoding();
var
  Vals, OutVals: TValueArray;
  Blob, Data: string;
  I: Int;
begin
  SetLength(Blob, 32);
  for I := 0 to 31 do
    Blob[I] := Byte(I);
  Blob[5] := 0;

  SetLength(Vals, 5);
  Vals[0] := NullValue();
  Vals[1] := IntValue(-1234567890123);
  Vals[2] := FloatValue(2.5);
  Vals[3] := TextValue('hello, 世界');
  Vals[4] := BlobValue(Blob);

  Data := EncodeValues(Vals);
  DecodeValues(Data, OutVals);

  AssertEquals('value count', Int32(5), Int32(Length(OutVals)));
  AssertEquals('null kind', Int32(Ord(vkNull)), Int32(Ord(OutVals[0].Kind)));
  AssertEquals('int value', Int64(-1234567890123), OutVals[1].IntVal);
  AssertTrue('float value', OutVals[2].FloatVal = 2.5);
  AssertEquals('text kind', Int32(Ord(vkText)), Int32(Ord(OutVals[3].Kind)));
  AssertEquals('text value', 'hello, 世界', OutVals[3].Data);
  AssertEquals('blob kind', Int32(Ord(vkBlob)), Int32(Ord(OutVals[4].Kind)));
  AssertTrue('blob with NUL round-trips', OutVals[4].Data = Blob);
  AssertEquals('blob length', Int32(32), Int32(Length(OutVals[4].Data)));
end;

procedure TSuzuneTableTest.TestCatalogAndTableCRUD();
var
  Db: TSuzuneDatabase;
  Tx: TSuzuneTransaction;
  Cat: TSuzuneCatalog;
  Tbl: TSuzuneTable;
  Def: TTableDef;
  Cols: TColumnDefArray;
  Rows, Got: TValueArray;
  R1, R2, R3, RowId: Int64;
  Found: Boolean;
begin
  Cols := MakeColumns();

  Db := TSuzuneDatabase.Create(FPath);
  try
    Tx := Db.BeginWrite();
    try
      Cat := TSuzuneCatalog.Create(Tx);
      Def := Cat.CreateTable('users', Cols);
      Tbl := TSuzuneTable.Create(Tx, Cat, Def);

      R1 := Tbl.Insert(MakeRow('Alice', 30));
      R2 := Tbl.Insert(MakeRow('Bob', 25));
      R3 := Tbl.Insert(MakeRow('Carol', 40));
      AssertEquals('first rowid', Int64(1), R1);
      AssertEquals('second rowid', Int64(2), R2);
      AssertEquals('third rowid', Int64(3), R3);

      AssertTrue('get Bob', Tbl.Get(R2, Got));
      AssertEquals('Bob name', 'Bob', Got[0].Data);
      AssertEquals('Bob age', Int64(25), Got[1].IntVal);

      AssertTrue('update Bob', Tbl.Update(R2, MakeRow('Robert', 26)));
      AssertTrue('get updated Bob', Tbl.Get(R2, Got));
      AssertEquals('updated name', 'Robert', Got[0].Data);
      AssertEquals('updated age', Int64(26), Got[1].IntVal);

      AssertTrue('delete Alice', Tbl.Delete(R1));
      AssertFalse('get deleted Alice', Tbl.Get(R1, Got));
      AssertFalse('delete missing row', Tbl.Delete(R1));

      Tx.Commit();
    finally
      Tx.Rollback();
    end;
  finally
    Db.Close();
  end;

  Db := TSuzuneDatabase.Create(FPath);
  try
    Tx := Db.BeginRead();
    try
      Cat := TSuzuneCatalog.Create(Tx);
      AssertTrue('table is in the catalog', Cat.FindTable('users', Def));
      Tbl := TSuzuneTable.Create(Tx, Cat, Def);

      AssertFalse('deleted row stays gone', Tbl.Get(1, Got));
      AssertTrue('updated row survives', Tbl.Get(2, Got));
      AssertEquals('surviving name', 'Robert', Got[0].Data);
      AssertEquals('surviving age', Int64(26), Got[1].IntVal);

      Found := Tbl.FirstRow(RowId, Got);
      AssertTrue('scan finds first row', Found);
      AssertEquals('first scanned rowid', Int64(2), RowId);
      AssertEquals('first scanned name', 'Robert', Got[0].Data);

      Found := Tbl.NextRow(RowId, Got);
      AssertTrue('scan finds second row', Found);
      AssertEquals('second scanned rowid', Int64(3), RowId);
      AssertEquals('second scanned name', 'Carol', Got[0].Data);

      AssertFalse('scan ends', Tbl.NextRow(RowId, Got));
    finally
      Tx.Rollback();
    end;
  finally
    Db.Close();
  end;
end;

procedure TSuzuneTableTest.TestTableRootSurvivesSplit();
const
  RowCount = 400;
var
  Db: TSuzuneDatabase;
  Tx: TSuzuneTransaction;
  Cat: TSuzuneCatalog;
  Tbl: TSuzuneTable;
  Def: TTableDef;
  Cols: TColumnDefArray;
  Row: TValueArray;
  InitialRoot, FinalRoot: TPageNo;
  I, Seen: Int;
  RowId: Int64;
  Pad: string;
begin
  SetLength(Pad, 120);
  for I := 0 to High(Pad) do
    Pad[I] := Byte(Ord('a') + (I mod 26));

  SetLength(Cols, 1);
  Cols[0].Name := 'payload';
  Cols[0].Kind := vkText;
  Cols[0].PrimaryKey := False;

  Db := TSuzuneDatabase.Create(FPath);
  try
    Tx := Db.BeginWrite();
    try
      Cat := TSuzuneCatalog.Create(Tx);
      Def := Cat.CreateTable('big', Cols);
      InitialRoot := Def.RootPage;
      Tbl := TSuzuneTable.Create(Tx, Cat, Def);

      for I := 1 to RowCount do
      begin
        SetLength(Row, 1);
        Row[0] := TextValue(Pad + IntToStr(I));
        Tbl.Insert(Row);
      end;

      Def := Tbl.Definition();
      FinalRoot := Def.RootPage;
      AssertTrue('table root changed after splits', FinalRoot <> InitialRoot);
      Tx.Commit();
    finally
      Tx.Rollback();
    end;
  finally
    Db.Close();
  end;

  Db := TSuzuneDatabase.Create(FPath);
  try
    Tx := Db.BeginRead();
    try
      Cat := TSuzuneCatalog.Create(Tx);
      AssertTrue('split table is catalogued', Cat.FindTable('big', Def));
      AssertEquals('catalog has final root', Int32(FinalRoot),
        Int32(Def.RootPage));
      Tbl := TSuzuneTable.Create(Tx, Cat, Def);

      Seen := 0;
      if Tbl.FirstRow(RowId, Row) then
      repeat
        Inc(Seen);
        AssertEquals('row order', Int64(Seen), RowId);
        AssertEquals('row payload prefix', 'a', Copy(Row[0].Data, 0, 1));
      until not Tbl.NextRow(RowId, Row);

      AssertEquals('all rows scan after split', Int32(RowCount), Int32(Seen));
      Tx.Commit();
    finally
      Tx.Rollback();
    end;
  finally
    Db.Close();
  end;
end;

procedure TSuzuneTableTest.TestCatalogRootSurvivesManyTables();
const
  TableCount = 150;
var
  Db: TSuzuneDatabase;
  Tx: TSuzuneTransaction;
  Cat: TSuzuneCatalog;
  Def: TTableDef;
  Cols: TColumnDefArray;
  I: Int;
  Name: string;
begin
  SetLength(Cols, 1);
  Cols[0].Name := 'value';
  Cols[0].Kind := vkText;
  Cols[0].PrimaryKey := False;

  Db := TSuzuneDatabase.Create(FPath);
  try
    Tx := Db.BeginWrite();
    try
      Cat := TSuzuneCatalog.Create(Tx);
      for I := 0 to TableCount - 1 do
      begin
        Name := 'table' + IntToStr(I);
        Def := Cat.CreateTable(Name, Cols);
      end;
      Tx.Commit();
    finally
      Tx.Rollback();
    end;
  finally
    Db.Close();
  end;

  Db := TSuzuneDatabase.Create(FPath);
  try
    Tx := Db.BeginRead();
    try
      Cat := TSuzuneCatalog.Create(Tx);
      for I := 0 to TableCount - 1 do
      begin
        Name := 'table' + IntToStr(I);
        AssertTrue('find table: ' + Name, Cat.FindTable(Name, Def));
        AssertTrue('table root is allocated: ' + Name, Def.RootPage <> 0);
      end;
      AssertFalse('missing table', Cat.FindTable('table' + IntToStr(TableCount), Def));
      Tx.Commit();
    finally
      Tx.Rollback();
    end;
  finally
    Db.Close();
  end;
end;

initialization
  RegisterTest(TSuzuneTableTest);

end.
