unit Suzune.Pager.Test;

// Tests for the SuzuDB raw page store and page format.

interface

uses
  SysUtils, IO.Channels, blaise.testing,
  Suzune.Types, Suzune.Errors, Suzune.Page, Suzune.Pager;

type
  TSuzunePagerTest = class(TTestCase)
  private
    FPath: string;
  protected
    procedure SetUp(); override;
    procedure TearDown(); override;
  published
    procedure TestPageRoundTripAndReopen();
    procedure TestChecksumDetectsCorruption();
    procedure TestInvalidPageNumbers();
  end;

implementation

procedure TSuzunePagerTest.SetUp();
begin
  FPath := GetCurrentDir() + DirectorySeparator + 'suzune_pager_test_' +
    IntToStr(GetProcessID()) + '.db';
  if FileExists(FPath) then
    DeleteFile(FPath);
end;

procedure TSuzunePagerTest.TearDown();
begin
  if FileExists(FPath) then
    DeleteFile(FPath);
end;

procedure TSuzunePagerTest.TestPageRoundTripAndReopen();
var
  Pager: TSuzunePager;
  Meta, ReadMeta: TMetaPage;
  MetaPage, DataPage, ReadPageBuf: TPageBuffer;
  Payload, ReadPayload: TPagePayload;
  Kind: TPageKind;
  I: Int;
  Same: Boolean;
begin
  Meta.PageCount := 2;
  Meta.FreeHead := 0;
  Meta.FreeCount := 0;
  Meta.ChangeCounter := 1;
  Meta.DatabaseId := 12345;
  MakeMetaPage(MetaPage, Meta);

  for I := 0 to High(Payload) do
    Payload[I] := Byte((I * 7 + 3) and $FF);
  MakeDataPage(DataPage, 1, Payload);

  Pager := TSuzunePager.Create(FPath);
  try
    AssertEquals('new file has no pages', Int64(0), Pager.FileSizeBytes());
    Pager.WritePage(0, MetaPage);
    Pager.WritePage(1, DataPage);
    Pager.Sync();
    AssertEquals('file holds two pages', Int32(2),
      Int32(Pager.FilePageCount()));
  finally
    Pager.Close();
  end;

  Pager := TSuzunePager.Create(FPath);
  try
    AssertEquals('reopened file holds two pages', Int32(2),
      Int32(Pager.FilePageCount()));

    Kind := Pager.ReadPage(0, ReadPageBuf);
    AssertEquals('meta page kind', Int32(Ord(pkMeta)), Int32(Ord(Kind)));
    ReadMeta := ReadMetaPage(ReadPageBuf);
    AssertEquals('meta page count', Int32(2), Int32(ReadMeta.PageCount));
    AssertEquals('meta database id', Int64(12345), Int64(ReadMeta.DatabaseId));

    Kind := Pager.ReadPage(1, ReadPageBuf);
    AssertEquals('data page kind', Int32(Ord(pkData)), Int32(Ord(Kind)));
    ExtractPayload(ReadPageBuf, ReadPayload);
    Same := True;
    for I := 0 to High(Payload) do
      if ReadPayload[I] <> Payload[I] then
        Same := False;
    AssertTrue('payload round-trips', Same);
  finally
    Pager.Close();
  end;
end;

procedure TSuzunePagerTest.TestChecksumDetectsCorruption();
var
  Pager: TSuzunePager;
  Channel: TFileChannel;
  Buf: TPageBuffer;
  Payload: TPagePayload;
  Caught: Boolean;
begin
  FillByte(Payload, SizeOf(Payload), 0);
  Payload[0] := 99;
  MakeDataPage(Buf, 1, Payload);

  Pager := TSuzunePager.Create(FPath);
  try
    Pager.WritePage(1, Buf);
  finally
    Pager.Close();
  end;

  Channel := TFileChannel.Create(FPath, caReadWrite, cdOpenExisting);
  try
    Channel.ReadFullyAt(Int64(1) * SuzunePageSize, @Buf[0], SuzunePageSize);
    Buf[SuzunePageHeaderSize] := Buf[SuzunePageHeaderSize] xor $FF;
    Channel.WriteAt(Int64(1) * SuzunePageSize, @Buf[0], SuzunePageSize);
    Channel.Sync(False);
  finally
    Channel.Close();
  end;

  Pager := TSuzunePager.Create(FPath);
  try
    Caught := False;
    try
      Pager.ReadPage(1, Buf);
    except
      Caught := True;
    end;
    AssertTrue('corrupted page is rejected', Caught);
  finally
    Pager.Close();
  end;
end;

procedure TSuzunePagerTest.TestInvalidPageNumbers();
var
  Pager: TSuzunePager;
  Buf: TPageBuffer;
  Caught: Boolean;
begin
  Pager := TSuzunePager.Create(FPath);
  try
    Caught := False;
    try
      Pager.ReadPage(0, Buf);
    except
      Caught := True;
    end;
    AssertTrue('reading a missing page is rejected', Caught);

    Pager.SetFilePageCount(3);
    AssertEquals('extended file page count', Int32(3),
      Int32(Pager.FilePageCount()));
  finally
    Pager.Close();
  end;
end;

initialization
  RegisterTest(TSuzunePagerTest);

end.
