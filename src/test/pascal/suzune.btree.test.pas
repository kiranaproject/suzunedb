unit Suzune.BTree.Test;

// Tests for the SuzuDB B+tree and overflow pages.

interface

uses
  SysUtils, blaise.testing,
  Suzune.Types, Suzune.Page, Suzune.Errors, Suzune.Database, Suzune.BTree;

type
  TSuzuneBTreeTest = class(TTestCase)
  private
    FPath: string;
    FWalPath: string;
    procedure DeleteDatabaseFiles();
  protected
    procedure SetUp(); override;
    procedure TearDown(); override;
  published
    procedure TestPutGetUpdateDelete();
    procedure TestManyKeysSplitTree();
    procedure TestOverflowValues();
    procedure TestSeekGE();
    procedure TestSeekAfterBulkDelete();
    procedure TestCountKeys();
  end;

implementation

procedure TSuzuneBTreeTest.SetUp();
begin
  FPath := GetCurrentDir() + DirectorySeparator + 'suzune_btree_test_' +
    IntToStr(GetProcessID()) + '.db';
  FWalPath := FPath + '-wal';
  DeleteDatabaseFiles();
end;

procedure TSuzuneBTreeTest.TearDown();
begin
  DeleteDatabaseFiles();
end;

procedure TSuzuneBTreeTest.DeleteDatabaseFiles();
begin
  if FileExists(FPath) then
    DeleteFile(FPath);
  if FileExists(FWalPath) then
    DeleteFile(FWalPath);
end;

function MakeLongKey(AIndex, ALength: Int): string;
begin
  Result := 'key' + IntToStr(AIndex) + ':';
  while Length(Result) < ALength do
    Result := Result + 'k';
end;

function MakeLongValue(AIndex, ALength: Int): string;
begin
  Result := 'val' + IntToStr(AIndex) + ':';
  while Length(Result) < ALength do
    Result := Result + 'v';
  if Length(Result) > ALength then
    Result := Copy(Result, 0, ALength);
end;

function MakeOrderedKey(AIndex, ALength: Int): string;
var
  S: string;
begin
  S := IntToStr(AIndex);
  while Length(S) < 4 do
    S := '0' + S;
  Result := 'key' + S + ':';
  while Length(Result) < ALength do
    Result := Result + 'k';
end;

function MakePatternValue(ALength: Int): string;
var
  I: Int;
begin
  SetLength(Result, ALength);
  for I := 0 to ALength - 1 do
    Result[I] := Byte((I mod 250) + 1);
end;

procedure TSuzuneBTreeTest.TestPutGetUpdateDelete();
var
  Db: TSuzuneDatabase;
  Tx: TSuzuneTransaction;
  Tree: TSuzuneBTree;
  Root: TPageNo;
  Value: string;
begin
  Db := TSuzuneDatabase.Create(FPath);
  try
    Tx := Db.BeginWrite();
    try
      Tree := TSuzuneBTree.Create(Tx, 0);
      Root := Tree.RootPage();

      Tree.Put('apple', 'red');
      Tree.Put('banana', 'yellow');
      Tree.Put('cherry', 'red');

      AssertTrue('find banana', Tree.Get('banana', Value));
      AssertEquals('banana value', 'yellow', Value);
      AssertTrue('exists apple', Tree.Exists('apple'));
      AssertFalse('missing key', Tree.Exists('durian'));

      Tree.Put('banana', 'green');
      AssertTrue('updated banana', Tree.Get('banana', Value));
      AssertEquals('updated value', 'green', Value);

      AssertTrue('delete apple', Tree.Delete('apple'));
      AssertFalse('apple is gone', Tree.Exists('apple'));
      AssertFalse('delete missing key', Tree.Delete('apple'));

      Root := Tree.RootPage();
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
      Tree := TSuzuneBTree.Create(Tx, Root);
      AssertTrue('banana survives reopen', Tree.Get('banana', Value));
      AssertEquals('banana value survives reopen', 'green', Value);
      AssertFalse('apple stays deleted after reopen', Tree.Exists('apple'));
      AssertTrue('cherry survives reopen', Tree.Exists('cherry'));
      Tx.Commit();
    finally
      Tx.Rollback();
    end;
  finally
    Db.Close();
  end;
end;

procedure TSuzuneBTreeTest.TestManyKeysSplitTree();
const
  KeyCount = 300;
  KeyLength = 200;
  ValueLength = 200;
var
  Db: TSuzuneDatabase;
  Tx: TSuzuneTransaction;
  Tree: TSuzuneBTree;
  Root, FinalRoot: TPageNo;
  I: Int;
  Key, Expected: string;
  Got: string;
begin
  Db := TSuzuneDatabase.Create(FPath);
  try
    Tx := Db.BeginWrite();
    try
      Tree := TSuzuneBTree.Create(Tx, 0);
      Root := Tree.RootPage();
      for I := 0 to KeyCount - 1 do
        Tree.Put(MakeLongKey(I, KeyLength), MakeLongValue(I, ValueLength));
      FinalRoot := Tree.RootPage();
      AssertTrue('tree root changed after splits', FinalRoot <> Root);
      Tx.Commit();
    finally
      Tx.Rollback();
    end;
  finally
    Db.Close();
  end;

  Root := FinalRoot;

  Db := TSuzuneDatabase.Create(FPath);
  try
    Tx := Db.BeginRead();
    try
      Tree := TSuzuneBTree.Create(Tx, Root);
      for I := 0 to KeyCount - 1 do
      begin
        Key := MakeLongKey(I, KeyLength);
        Expected := MakeLongValue(I, ValueLength);
        AssertTrue('key found: ' + IntToStr(I), Tree.Get(Key, Got));
        AssertTrue('value matches: ' + IntToStr(I), Got = Expected);
      end;
      AssertFalse('absent key is not found', Tree.Exists(MakeLongKey(KeyCount, KeyLength)));
      Tx.Commit();
    finally
      Tx.Rollback();
    end;
  finally
    Db.Close();
  end;

  // Delete every other key and verify the remaining entries.
  Db := TSuzuneDatabase.Create(FPath);
  try
    Tx := Db.BeginWrite();
    try
      Tree := TSuzuneBTree.Create(Tx, Root);
      for I := 0 to KeyCount - 1 do
        if (I mod 2) = 0 then
          AssertTrue('delete even key: ' + IntToStr(I),
            Tree.Delete(MakeLongKey(I, KeyLength)));
      Root := Tree.RootPage();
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
      Tree := TSuzuneBTree.Create(Tx, Root);
      for I := 0 to KeyCount - 1 do
      begin
        Key := MakeLongKey(I, KeyLength);
        Expected := MakeLongValue(I, ValueLength);
        if (I mod 2) = 0 then
          AssertFalse('even key is deleted: ' + IntToStr(I), Tree.Exists(Key))
        else
        begin
          AssertTrue('odd key remains: ' + IntToStr(I), Tree.Get(Key, Got));
          AssertTrue('odd value matches: ' + IntToStr(I), Got = Expected);
        end;
      end;
      Tx.Commit();
    finally
      Tx.Rollback();
    end;
  finally
    Db.Close();
  end;
end;

procedure TSuzuneBTreeTest.TestOverflowValues();
var
  Db: TSuzuneDatabase;
  Tx: TSuzuneTransaction;
  Tree: TSuzuneBTree;
  Root: TPageNo;
  Big, Bigger, Got, Small: string;
  Meta: TMetaPage;
begin
  Big := MakePatternValue(5000);
  Bigger := MakePatternValue(12000);
  Small := 'small';

  Db := TSuzuneDatabase.Create(FPath);
  try
    Tx := Db.BeginWrite();
    try
      Tree := TSuzuneBTree.Create(Tx, 0);
      Tree.Put('big', Big);
      AssertTrue('read overflow value', Tree.Get('big', Got));
      AssertTrue('overflow value matches', Got = Big);

      Tree.Put('small', Small);
      Tree.Put('big', Bigger);
      AssertTrue('read updated overflow value', Tree.Get('big', Got));
      AssertTrue('updated overflow value matches', Got = Bigger);

      Tree.Put('big', Big);
      Tree.Put('big', Small);
      AssertTrue('read shrunk value', Tree.Get('big', Got));
      AssertEquals('shrunk value matches', Small, Got);

      Tree.Delete('big');
      AssertFalse('deleted overflow key', Tree.Exists('big'));
      Meta := Tx.MetaInfo();
      AssertTrue('overflow pages were freed', Meta.FreeCount > 0);

      Root := Tree.RootPage();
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
      Tree := TSuzuneBTree.Create(Tx, Root);
      AssertFalse('overflow key stays deleted', Tree.Exists('big'));
      AssertTrue('small key remains', Tree.Get('small', Got));
      AssertEquals('small value remains', Small, Got);
      Tx.Commit();
    finally
      Tx.Rollback();
    end;
  finally
    Db.Close();
  end;
end;

procedure TSuzuneBTreeTest.TestSeekGE();
const
  KeyCount = 120;
  KeyLength = 120;
var
  Db: TSuzuneDatabase;
  Tx: TSuzuneTransaction;
  Tree: TSuzuneBTree;
  Root: TPageNo;
  I, Count: Int;
  FoundKey, Got, Target: string;
begin
  Db := TSuzuneDatabase.Create(FPath);
  try
    Tx := Db.BeginWrite();
    try
      Tree := TSuzuneBTree.Create(Tx, 0);
      AssertFalse('seek on empty tree',
        Tree.SeekGE('anything', FoundKey, Got));
      for I := 0 to KeyCount - 1 do
        Tree.Put(MakeOrderedKey(I, KeyLength), MakeLongValue(I, KeyLength));
      Root := Tree.RootPage();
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
      Tree := TSuzuneBTree.Create(Tx, Root);
      AssertTrue('seek before first', Tree.SeekGE('a', FoundKey, Got));
      AssertEquals('before first lands on first',
        MakeOrderedKey(0, KeyLength), FoundKey);

      AssertTrue('seek exact key',
        Tree.SeekGE(MakeOrderedKey(50, KeyLength), FoundKey, Got));
      AssertEquals('exact key', MakeOrderedKey(50, KeyLength), FoundKey);
      AssertEquals('exact value', MakeLongValue(50, KeyLength), Got);

      Target := MakeOrderedKey(50, KeyLength) + 'z';
      AssertTrue('seek between keys', Tree.SeekGE(Target, FoundKey, Got));
      AssertEquals('between keys lands on next',
        MakeOrderedKey(51, KeyLength), FoundKey);

      AssertFalse('seek after last', Tree.SeekGE('zzz', FoundKey, Got));

      AssertTrue('seek GT before first', Tree.SeekGT('a', FoundKey, Got));
      AssertEquals('seek GT before first lands on first',
        MakeOrderedKey(0, KeyLength), FoundKey);
      AssertTrue('seek GT between keys', Tree.SeekGT(Target, FoundKey, Got));
      AssertEquals('seek GT between lands on next',
        MakeOrderedKey(51, KeyLength), FoundKey);
      AssertFalse('seek GT after last', Tree.SeekGT('zzz', FoundKey, Got));

      AssertTrue('seek GT exact key',
        Tree.SeekGT(MakeOrderedKey(50, KeyLength), FoundKey, Got));
      AssertEquals('seek GT skips equal value',
        MakeOrderedKey(51, KeyLength), FoundKey);

      AssertTrue('seek for iteration',
        Tree.SeekGE(MakeOrderedKey(100, KeyLength), FoundKey, Got));
      AssertEquals('iteration start', MakeOrderedKey(100, KeyLength), FoundKey);
      Count := 1;
      while Tree.Next(FoundKey, Got) do
        Inc(Count);
      AssertEquals('remaining keys after seek', Int32(KeyCount - 100),
        Int32(Count));

      for I := 0 to KeyCount - 2 do
      begin
        AssertTrue('seek exact loop ' + IntToStr(I),
          Tree.SeekGE(MakeOrderedKey(I, KeyLength), FoundKey, Got));
        AssertEquals('seek exact key loop ' + IntToStr(I),
          MakeOrderedKey(I, KeyLength), FoundKey);
        AssertTrue('seek next loop ' + IntToStr(I),
          Tree.Next(FoundKey, Got));
        AssertEquals('seek next key loop ' + IntToStr(I),
          MakeOrderedKey(I + 1, KeyLength), FoundKey);
        AssertTrue('seek GT loop ' + IntToStr(I),
          Tree.SeekGT(MakeOrderedKey(I, KeyLength), FoundKey, Got));
        AssertEquals('seek GT key loop ' + IntToStr(I),
          MakeOrderedKey(I + 1, KeyLength), FoundKey);
      end;
      AssertTrue('seek last key',
        Tree.SeekGE(MakeOrderedKey(KeyCount - 1, KeyLength), FoundKey, Got));
      AssertFalse('next after last key', Tree.Next(FoundKey, Got));
      AssertFalse('seek GT past last key',
        Tree.SeekGT(MakeOrderedKey(KeyCount - 1, KeyLength), FoundKey, Got));
      Tx.Commit();
    finally
      Tx.Rollback();
    end;
  finally
    Db.Close();
  end;

  // Seeking to a deleted key lands on the next surviving key.
  Db := TSuzuneDatabase.Create(FPath);
  try
    Tx := Db.BeginWrite();
    try
      Tree := TSuzuneBTree.Create(Tx, Root);
      AssertTrue('delete key 50',
        Tree.Delete(MakeOrderedKey(50, KeyLength)));
      Root := Tree.RootPage();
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
      Tree := TSuzuneBTree.Create(Tx, Root);
      AssertTrue('seek to deleted key',
        Tree.SeekGE(MakeOrderedKey(50, KeyLength), FoundKey, Got));
      AssertEquals('deleted key lands on next',
        MakeOrderedKey(51, KeyLength), FoundKey);
      AssertEquals('next value after deleted key',
        MakeLongValue(51, KeyLength), Got);
      Tx.Commit();
    finally
      Tx.Rollback();
    end;
  finally
    Db.Close();
  end;
end;

procedure TSuzuneBTreeTest.TestSeekAfterBulkDelete();
const
  KeyCount = 100;
  KeyLength = 100;
var
  Db: TSuzuneDatabase;
  Tx: TSuzuneTransaction;
  Tree: TSuzuneBTree;
  Root: TPageNo;
  I, Count: Int;
  FoundKey, Got: string;
begin
  Db := TSuzuneDatabase.Create(FPath);
  try
    Tx := Db.BeginWrite();
    try
      Tree := TSuzuneBTree.Create(Tx, 0);
      for I := 0 to KeyCount - 1 do
        Tree.Put(MakeOrderedKey(I, KeyLength), MakeLongValue(I, KeyLength));
      Root := Tree.RootPage();
      Tx.Commit();
    finally
      Tx.Rollback();
    end;
  finally
    Db.Close();
  end;

  Db := TSuzuneDatabase.Create(FPath);
  try
    Tx := Db.BeginWrite();
    try
      Tree := TSuzuneBTree.Create(Tx, Root);
      for I := 30 to 60 do
        AssertTrue('bulk delete ' + IntToStr(I),
          Tree.Delete(MakeOrderedKey(I, KeyLength)));
      Root := Tree.RootPage();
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
      Tree := TSuzuneBTree.Create(Tx, Root);
      AssertTrue('seek at start of deleted range',
        Tree.SeekGE(MakeOrderedKey(30, KeyLength), FoundKey, Got));
      AssertEquals('deleted range seeks to first survivor',
        MakeOrderedKey(61, KeyLength), FoundKey);
      AssertTrue('seek in middle of deleted range',
        Tree.SeekGE(MakeOrderedKey(45, KeyLength), FoundKey, Got));
      AssertEquals('middle of deleted range seeks to survivor',
        MakeOrderedKey(61, KeyLength), FoundKey);
      AssertTrue('seek GT at end of deleted range',
        Tree.SeekGT(MakeOrderedKey(60, KeyLength), FoundKey, Got));
      AssertEquals('seek GT end of deleted range',
        MakeOrderedKey(61, KeyLength), FoundKey);
      AssertTrue('seek before deleted range',
        Tree.SeekGE(MakeOrderedKey(29, KeyLength), FoundKey, Got));
      AssertEquals('key before deleted range', MakeOrderedKey(29, KeyLength),
        FoundKey);

      Count := 0;
      AssertTrue('seek for survivor iteration',
        Tree.SeekGE(MakeOrderedKey(61, KeyLength), FoundKey, Got));
      Inc(Count);
      while Tree.Next(FoundKey, Got) do
        Inc(Count);
      AssertEquals('survivor count after deleted range',
        Int32(KeyCount - 61), Int32(Count));
      Tx.Commit();
    finally
      Tx.Rollback();
    end;
  finally
    Db.Close();
  end;
end;

procedure TSuzuneBTreeTest.TestCountKeys();
const
  KeyCount = 120;
  KeyLength = 80;
var
  Db: TSuzuneDatabase;
  Tx: TSuzuneTransaction;
  Tree: TSuzuneBTree;
  Root: TPageNo;
  I, Iterated: Int;
  Key, Value: string;
  More: Boolean;
begin
  Db := TSuzuneDatabase.Create(FPath);
  try
    Tx := Db.BeginWrite();
    try
      Tree := TSuzuneBTree.Create(Tx, 0);
      AssertEquals('empty tree counts zero', Int32(0),
        Int32(Tree.CountKeys()));
      Tree.Put('', MakeLongValue(0, 8));   // reserved empty key
      for I := 0 to KeyCount - 1 do
        Tree.Put(MakeOrderedKey(I, KeyLength),
          MakeLongValue(I, KeyLength));
      Root := Tree.RootPage();
      AssertEquals('count includes empty key', Int32(KeyCount + 1),
        Int32(Tree.CountKeys()));

      Iterated := 0;
      More := Tree.First(Key, Value);
      while More do
      begin
        Inc(Iterated);
        More := Tree.Next(Key, Value);
      end;
      AssertEquals('count agrees with iteration', Int32(Iterated),
        Int32(Tree.CountKeys()));

      for I := 0 to 39 do
        AssertTrue('delete ' + IntToStr(I),
          Tree.Delete(MakeOrderedKey(I, KeyLength)));
      AssertEquals('count after deletes', Int32(KeyCount - 40 + 1),
        Int32(Tree.CountKeys()));
      Root := Tree.RootPage();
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
      Tree := TSuzuneBTree.Create(Tx, Root);
      AssertEquals('count survives reopen', Int32(KeyCount - 40 + 1),
        Int32(Tree.CountKeys()));
      Tx.Commit();
    finally
      Tx.Rollback();
    end;
  finally
    Db.Close();
  end;
end;

initialization
  RegisterTest(TSuzuneBTreeTest);

end.
