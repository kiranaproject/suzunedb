unit Suzune.BTree;

// Suzune.BTree
// ============
// A transactional B+tree over SuzuDB pages.
//
// Every node is a pkData page whose payload begins with a 12-byte node header
// and then a slotted-page layout: an array of UInt16 offsets at the start of
// the payload, and variable-length cells growing down from the end.
//
//   leaf cell:     keyLen:UInt16, valLenField:UInt16, key bytes, value bytes
//   internal cell: keyLen:UInt16, child:UInt32, key bytes
//
// Keys are byte strings compared lexicographically as unsigned bytes. Leaf
// cells hold values inline up to BTreeInlineValueLimit bytes; larger values
// are stored in a chain of overflow pages and the leaf cell carries a
// reference instead. Keys are currently capped at BTreeMaxKeyLength bytes.
//
// Internal pages have keyCount cells plus one rightmost child. For cell i,
// child[i] holds keys below key[i]; the rightmost child holds keys at or
// above key[last]. This makes the keys lower bounds of the child to their
// right.
//
// Deletion removes a key from its leaf (and frees any overflow chain), but
// does not yet merge underfull nodes or reclaim empty ones. Those nodes stay
// in the tree and keep lookup correct; node merging is future work.

interface

uses
  SysUtils, Suzune.Errors, Suzune.Types, Suzune.Page, Suzune.Database;

const
  BTreeMaxKeyLength = 1024;
  BTreeInlineValueLimit = 1024;

  NodeHeaderSize = 12;
  NodeTypeOffset = 0;
  NodeCountOffset = 2;
  NodeContentOffset = 4;
  NodeFragmentedOffset = 6;
  NodeRightChildOffset = 8;
  NodePtrArrayOffset = 12;

  NodeLeafType = 0;
  NodeInternalType = 1;

  LeafCellHeaderSize = 4;
  InternalCellHeaderSize = 6;

  OverflowFlag = $8000;
  OverflowPageHeaderSize = 6;
  OverflowChunkSize = SuzunePagePayloadSize - OverflowPageHeaderSize;

type
  TNodeCellBytes = array of Byte;
  TCellArray = array of TNodeCellBytes;

  TNodeStackEntry = record
    PageNo: TPageNo;
    NodeTyp: Byte;
    Index: Int;
    Count: Int;
    RightChild: TPageNo;
  end;

  TSuzuneBTree = class
  private
    FTx: TSuzuneTransaction;
    FRoot: TPageNo;
    FStack: array of TNodeStackEntry;
    FStackCount: Int;

    function FindLeaf(const AKey: string; out APageNo: TPageNo;
      var APage: TPageBuffer; out AIndex: Int): Boolean;
    function SeekInternal(const AKey: string; AStrict: Boolean;
      out AKeyFound, AValueFound: string): Boolean;
    function ReadLeafValue(const P: TPageBuffer; ACellOff: Int): string;
    function MakeLeafCell(const AKey, AValue: string): TNodeCellBytes;
    function InsertRec(APageNo: TPageNo; const AKey, AValue: string;
      out ASplitKey: string; out ARightPage: TPageNo): Boolean;
    function WriteOverflow(const AValue: string): TPageNo;
    procedure ReadOverflow(AFirstPage: TPageNo; ATotalLen: UInt32;
      var AValue: string);
    procedure FreeOverflow(AFirstPage: TPageNo);
    procedure FreeLeafCellOverflow(const ACell: TNodeCellBytes);
    procedure FreeNode(APageNo: TPageNo);
    procedure StackPush(APageNo: TPageNo; ANType: Byte; AIndex, ACount: Int;
      ARightChild: TPageNo);
    procedure DescendToLeaf(AChildPage: TPageNo);
    function StackTopIndex(): Int;
  public
    constructor Create(ATx: TSuzuneTransaction; ARootPageNo: TPageNo = 0);
    function RootPage(): TPageNo;
    function Get(const AKey: string; var AValue: string): Boolean;
    procedure Put(const AKey, AValue: string);
    function Delete(const AKey: string): Boolean;
    function Exists(const AKey: string): Boolean;
    // Count all keys in the tree without reading or decoding values. The
    // reserved empty key, when present, is counted like any other key.
    function CountKeys(): Int;
    function First(out AKey, AValue: string): Boolean;
    function Next(out AKey, AValue: string): Boolean;
    // Position at the first key >= AKey and return it. Subsequent Next calls
    // continue after the returned key. Returns False when no such key exists.
    function SeekGE(const AKey: string; out AKeyFound,
      AValueFound: string): Boolean;
    // Position at the first key > AKey so a caller can iterate an exact
    // prefix regardless of any longer key that starts with it.
    function SeekGT(const AKey: string; out AKeyFound,
      AValueFound: string): Boolean;
    // Free every page (including overflow chains) reachable from the root.
    // The tree becomes empty and must not be used afterwards.
    procedure FreeTree();
  end;

implementation

{ ---- node layout helpers -------------------------------------------------- }

function CompareKeys(const A, B: string): Int;
var
  I, Len: Int;
  BA, BB: Byte;
begin
  Len := Length(A);
  if Length(B) < Len then
    Len := Length(B);
  for I := 0 to Len - 1 do
  begin
    BA := A[I];
    BB := B[I];
    if BA < BB then
    begin
      Result := -1;
      Exit;
    end;
    if BA > BB then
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

function NodeType(const P: TPageBuffer): Byte;
begin
  Result := P[SuzunePageHeaderSize + NodeTypeOffset];
end;

function NodeCount(const P: TPageBuffer): Int;
begin
  Result := ReadUInt16LE(P, SuzunePageHeaderSize + NodeCountOffset);
end;

function NodeContentStart(const P: TPageBuffer): Int;
begin
  Result := ReadUInt16LE(P, SuzunePageHeaderSize + NodeContentOffset);
end;

function NodeRightChild(const P: TPageBuffer): TPageNo;
begin
  Result := ReadUInt32LE(P, SuzunePageHeaderSize + NodeRightChildOffset);
end;

procedure SetNodeHeader(var P: TPageBuffer; AType: Byte; ACount, AContentStart,
  AFragmented: Int; ARightChild: TPageNo);
begin
  P[SuzunePageHeaderSize + NodeTypeOffset] := AType;
  P[SuzunePageHeaderSize + NodeTypeOffset + 1] := 0;
  WriteUInt16LE(P, SuzunePageHeaderSize + NodeCountOffset, UInt16(ACount));
  WriteUInt16LE(P, SuzunePageHeaderSize + NodeContentOffset,
    UInt16(AContentStart));
  WriteUInt16LE(P, SuzunePageHeaderSize + NodeFragmentedOffset,
    UInt16(AFragmented));
  WriteUInt32LE(P, SuzunePageHeaderSize + NodeRightChildOffset, ARightChild);
end;

function NodeCellOffset(const P: TPageBuffer; AIndex: Int): Int;
begin
  Result := ReadUInt16LE(P, SuzunePageHeaderSize + NodePtrArrayOffset +
    AIndex * 2);
end;

procedure SetNodeCellOffset(var P: TPageBuffer; AIndex, AOffset: Int);
begin
  WriteUInt16LE(P, SuzunePageHeaderSize + NodePtrArrayOffset + AIndex * 2,
    UInt16(AOffset));
end;

function LeafPageCellSize(const P: TPageBuffer; ACellOff: Int): Int;
var
  KeyLen: Int;
  ValField: UInt16;
begin
  KeyLen := ReadUInt16LE(P, SuzunePageHeaderSize + ACellOff);
  ValField := ReadUInt16LE(P, SuzunePageHeaderSize + ACellOff + 2);
  if (ValField and UInt16(OverflowFlag)) <> 0 then
    Result := LeafCellHeaderSize + KeyLen + 8
  else
    Result := LeafCellHeaderSize + KeyLen + Int(ValField);
end;

function InternalPageCellSize(const P: TPageBuffer; ACellOff: Int): Int;
begin
  Result := InternalCellHeaderSize +
    Int(ReadUInt16LE(P, SuzunePageHeaderSize + ACellOff));
end;

function LeafPageKey(const P: TPageBuffer; ACellOff: Int): string;
var
  KeyLen: Int;
begin
  KeyLen := ReadUInt16LE(P, SuzunePageHeaderSize + ACellOff);
  SetLength(Result, KeyLen);
  if KeyLen > 0 then
    Move(P[SuzunePageHeaderSize + ACellOff + LeafCellHeaderSize],
      PByte(PChar(Result))^, KeyLen);
end;

function InternalPageKey(const P: TPageBuffer; ACellOff: Int): string;
var
  KeyLen: Int;
begin
  KeyLen := ReadUInt16LE(P, SuzunePageHeaderSize + ACellOff);
  SetLength(Result, KeyLen);
  if KeyLen > 0 then
    Move(P[SuzunePageHeaderSize + ACellOff + InternalCellHeaderSize],
      PByte(PChar(Result))^, KeyLen);
end;

function InternalPageChild(const P: TPageBuffer; ACellOff: Int): TPageNo;
begin
  Result := ReadUInt32LE(P, SuzunePageHeaderSize + ACellOff + 2);
end;

{ ---- cell-byte helpers ---------------------------------------------------- }

function LeafBytesKey(const ACell: TNodeCellBytes): string;
var
  KeyLen: Int;
begin
  KeyLen := ReadUInt16LE(ACell, 0);
  SetLength(Result, KeyLen);
  if KeyLen > 0 then
    Move(ACell[LeafCellHeaderSize], PByte(PChar(Result))^, KeyLen);
end;

function LeafBytesKeyLen(const ACell: TNodeCellBytes): Int;
begin
  Result := ReadUInt16LE(ACell, 0);
end;

function LeafBytesIsOverflow(const ACell: TNodeCellBytes): Boolean;
begin
  Result := (ReadUInt16LE(ACell, 2) and UInt16(OverflowFlag)) <> 0;
end;

function LeafBytesOverflowPage(const ACell: TNodeCellBytes): TPageNo;
begin
  Result := ReadUInt32LE(ACell, LeafCellHeaderSize + LeafBytesKeyLen(ACell));
end;

function InternalBytesKey(const ACell: TNodeCellBytes): string;
var
  KeyLen: Int;
begin
  KeyLen := ReadUInt16LE(ACell, 0);
  SetLength(Result, KeyLen);
  if KeyLen > 0 then
    Move(ACell[InternalCellHeaderSize], PByte(PChar(Result))^, KeyLen);
end;

function InternalBytesChild(const ACell: TNodeCellBytes): TPageNo;
begin
  Result := ReadUInt32LE(ACell, 2);
end;

function MakeInternalCell(const AKey: string; AChild: TPageNo): TNodeCellBytes;
var
  KeyLen, Size: Int;
begin
  KeyLen := Length(AKey);
  Size := InternalCellHeaderSize + KeyLen;
  SetLength(Result, Size);
  WriteUInt16LE(Result, 0, UInt16(KeyLen));
  WriteUInt32LE(Result, 2, AChild);
  if KeyLen > 0 then
    Move(PByte(PChar(AKey))^, Result[InternalCellHeaderSize], KeyLen);
end;

{ ---- page packing --------------------------------------------------------- }

function CellsFit(const ACells: TCellArray): Boolean;
var
  Total, I: Int;
begin
  Total := NodeHeaderSize + Length(ACells) * 2;
  for I := 0 to High(ACells) do
    Total := Total + Length(ACells[I]);
  Result := Total <= SuzunePagePayloadSize;
end;

procedure BuildNodeFromCells(var APage: TPageBuffer; APageNo: TPageNo;
  AType: Byte; const ACells: TCellArray; ARightChild: TPageNo);
var
  I, Offset, Size: Int;
begin
  FillByte(APage, SizeOf(APage), 0);
  Offset := SuzunePagePayloadSize;
  for I := 0 to High(ACells) do
  begin
    Size := Length(ACells[I]);
    if Size = 0 then
      raise ESuzuneError.Create('Empty B-tree cell');
    Offset := Offset - Size;
    if Offset < NodeHeaderSize then
      raise ESuzuneError.Create('B-tree node does not fit in a page');
    Move(ACells[I][0], APage[SuzunePageHeaderSize + Offset], Size);
    WriteUInt16LE(APage, SuzunePageHeaderSize + NodePtrArrayOffset + I * 2,
      UInt16(Offset));
  end;

  SetNodeHeader(APage, AType, Length(ACells), Offset, 0, ARightChild);
  StampPageHeader(APage, APageNo, pkData);
  SealPage(APage);
end;

function ExtractCells(const P: TPageBuffer; AType: Byte): TCellArray;
var
  Count, I, Off, Size: Int;
begin
  Count := NodeCount(P);
  SetLength(Result, Count);
  for I := 0 to Count - 1 do
  begin
    Off := NodeCellOffset(P, I);
    if AType = NodeLeafType then
      Size := LeafPageCellSize(P, Off)
    else
      Size := InternalPageCellSize(P, Off);
    SetLength(Result[I], Size);
    if Size > 0 then
      Move(P[SuzunePageHeaderSize + Off], Result[I][0], Size);
  end;
end;

procedure InsertCell(var ACells: TCellArray; AIndex: Int;
  const ACell: TNodeCellBytes);
var
  I: Int;
begin
  SetLength(ACells, Length(ACells) + 1);
  I := High(ACells);
  while I > AIndex do
  begin
    ACells[I] := ACells[I - 1];
    Dec(I);
  end;
  ACells[AIndex] := ACell;
end;

procedure DeleteCell(var ACells: TCellArray; AIndex: Int);
var
  I: Int;
begin
  for I := AIndex to High(ACells) - 1 do
    ACells[I] := ACells[I + 1];
  SetLength(ACells, Length(ACells) - 1);
end;

procedure SplitCellsForFit(const ACells: TCellArray; out ALeft,
  ARight: TCellArray);
var
  Count, TotalBytes, LeftBytes, LeftTotal, RightTotal, MaxSide, BestMax,
  Best, SplitAt, I: Int;
begin
  Count := Length(ACells);
  if Count < 2 then
    raise ESuzuneError.Create('B-tree node with a single oversized cell');

  TotalBytes := 0;
  for I := 0 to Count - 1 do
    TotalBytes := TotalBytes + Length(ACells[I]);

  Best := -1;
  BestMax := High(Int);
  LeftBytes := 0;
  for SplitAt := 1 to Count - 1 do
  begin
    LeftBytes := LeftBytes + Length(ACells[SplitAt - 1]);
    LeftTotal := NodeHeaderSize + SplitAt * 2 + LeftBytes;
    RightTotal := NodeHeaderSize + (Count - SplitAt) * 2 +
      (TotalBytes - LeftBytes);
    if (LeftTotal <= SuzunePagePayloadSize) and
       (RightTotal <= SuzunePagePayloadSize) then
    begin
      MaxSide := LeftTotal;
      if RightTotal > MaxSide then
        MaxSide := RightTotal;
      if MaxSide < BestMax then
      begin
        BestMax := MaxSide;
        Best := SplitAt;
      end;
    end;
  end;

  if Best < 0 then
    raise ESuzuneError.Create('B-tree node cannot be split to fit a page');

  SetLength(ALeft, Best);
  for I := 0 to Best - 1 do
    ALeft[I] := ACells[I];
  SetLength(ARight, Count - Best);
  for I := Best to Count - 1 do
    ARight[I - Best] := ACells[I];
end;

procedure SplitInternalCells(const ACells: TCellArray; out ALeft, ARight: TCellArray;
  out APromotedIndex: Int);
var
  Count, TotalBytes, I, Promote, LeftBytes, LeftTotal, RightTotal, MaxSide,
  BestMax, Best: Int;
begin
  Count := Length(ACells);
  if Count < 1 then
    raise ESuzuneError.Create('Cannot split an empty internal node');

  TotalBytes := 0;
  for I := 0 to Count - 1 do
    TotalBytes := TotalBytes + Length(ACells[I]);

  Best := -1;
  BestMax := High(Int);
  for Promote := 0 to Count - 1 do
  begin
    LeftBytes := 0;
    for I := 0 to Promote - 1 do
      LeftBytes := LeftBytes + Length(ACells[I]);
    LeftTotal := NodeHeaderSize + Promote * 2 + LeftBytes;
    RightTotal := NodeHeaderSize + (Count - Promote - 1) * 2 +
      (TotalBytes - LeftBytes - Length(ACells[Promote]));
    if (LeftTotal <= SuzunePagePayloadSize) and
       (RightTotal <= SuzunePagePayloadSize) then
    begin
      MaxSide := LeftTotal;
      if RightTotal > MaxSide then
        MaxSide := RightTotal;
      if MaxSide < BestMax then
      begin
        BestMax := MaxSide;
        Best := Promote;
      end;
    end;
  end;

  if Best < 0 then
    raise ESuzuneError.Create('B-tree internal node cannot be split');

  APromotedIndex := Best;

  SetLength(ALeft, Best);
  for I := 0 to Best - 1 do
    ALeft[I] := ACells[I];
  SetLength(ARight, Count - Best - 1);
  for I := Best + 1 to Count - 1 do
    ARight[I - Best - 1] := ACells[I];
end;

{ ---- TSuzuneBTree --------------------------------------------------------- }

constructor TSuzuneBTree.Create(ATx: TSuzuneTransaction;
  ARootPageNo: TPageNo = 0);
var
  P: TPageBuffer;
  Cells: TCellArray;
begin
  inherited Create();
  FTx := ATx;
  FStackCount := 0;
  if ARootPageNo = 0 then
  begin
    FRoot := FTx.AllocatePage();
    BuildNodeFromCells(P, FRoot, NodeLeafType, Cells, 0);
    FTx.WritePage(FRoot, P);
  end
  else
    FRoot := ARootPageNo;
end;

function TSuzuneBTree.RootPage(): TPageNo;
begin
  Result := FRoot;
end;

function TSuzuneBTree.FindLeaf(const AKey: string; out APageNo: TPageNo;
  var APage: TPageBuffer; out AIndex: Int): Boolean;
var
  NodeNo: TPageNo;
  Kind: TPageKind;
  Count, I, Off, Child: Int;
  Key: string;
  NType: Byte;
begin
  NodeNo := FRoot;
  while True do
  begin
    Kind := FTx.ReadPage(NodeNo, APage);
    if Kind <> pkData then
      raise ESuzuneCorruptError.Create('B-tree page is not a data page');
    NType := NodeType(APage);

    if NType = NodeLeafType then
    begin
      Count := NodeCount(APage);
      I := 0;
      while I < Count do
      begin
        Off := NodeCellOffset(APage, I);
        Key := LeafPageKey(APage, Off);
        if CompareKeys(Key, AKey) >= 0 then
          Break;
        Inc(I);
      end;

      APageNo := NodeNo;
      AIndex := I;
      if I < Count then
      begin
        Off := NodeCellOffset(APage, I);
        Key := LeafPageKey(APage, Off);
        Result := CompareKeys(Key, AKey) = 0;
      end
      else
        Result := False;
      Exit;
    end;

    if NType = NodeInternalType then
    begin
      Count := NodeCount(APage);
      I := 0;
      while I < Count do
      begin
        Off := NodeCellOffset(APage, I);
        Key := InternalPageKey(APage, Off);
        if CompareKeys(AKey, Key) < 0 then
          Break;
        Inc(I);
      end;

      if I < Count then
      begin
        Off := NodeCellOffset(APage, I);
        Child := InternalPageChild(APage, Off);
      end
      else
        Child := NodeRightChild(APage);

      if Child = 0 then
        raise ESuzuneCorruptError.Create('B-tree internal node has no child');
      NodeNo := Child;
    end
    else
      raise ESuzuneCorruptError.Create('Unknown B-tree node type');
  end;
end;

function TSuzuneBTree.ReadLeafValue(const P: TPageBuffer;
  ACellOff: Int): string;
var
  KeyLen: Int;
  ValField: UInt16;
  ValLen: Int;
  FirstPage: TPageNo;
  TotalLen: UInt32;
begin
  KeyLen := ReadUInt16LE(P, SuzunePageHeaderSize + ACellOff);
  ValField := ReadUInt16LE(P, SuzunePageHeaderSize + ACellOff + 2);
  if (ValField and UInt16(OverflowFlag)) <> 0 then
  begin
    FirstPage := ReadUInt32LE(P, SuzunePageHeaderSize + ACellOff +
      LeafCellHeaderSize + KeyLen);
    TotalLen := ReadUInt32LE(P, SuzunePageHeaderSize + ACellOff +
      LeafCellHeaderSize + KeyLen + 4);
    ReadOverflow(FirstPage, TotalLen, Result);
  end
  else
  begin
    ValLen := Int(ValField);
    SetLength(Result, ValLen);
    if ValLen > 0 then
      Move(P[SuzunePageHeaderSize + ACellOff + LeafCellHeaderSize + KeyLen],
        PByte(PChar(Result))^, ValLen);
  end;
end;

function TSuzuneBTree.MakeLeafCell(const AKey,
  AValue: string): TNodeCellBytes;
var
  KeyLen, ValLen, Size: Int;
  FirstPage: TPageNo;
  ValField: UInt16;
  UseOverflow: Boolean;
begin
  KeyLen := Length(AKey);
  ValLen := Length(AValue);
  UseOverflow := ValLen > BTreeInlineValueLimit;

  if UseOverflow then
  begin
    FirstPage := WriteOverflow(AValue);
    ValField := UInt16(OverflowFlag);
    Size := LeafCellHeaderSize + KeyLen + 8;
  end
  else
  begin
    FirstPage := 0;
    ValField := UInt16(ValLen);
    Size := LeafCellHeaderSize + KeyLen + ValLen;
  end;

  SetLength(Result, Size);
  WriteUInt16LE(Result, 0, UInt16(KeyLen));
  WriteUInt16LE(Result, 2, ValField);
  if KeyLen > 0 then
    Move(PByte(PChar(AKey))^, Result[LeafCellHeaderSize], KeyLen);

  if UseOverflow then
  begin
    WriteUInt32LE(Result, LeafCellHeaderSize + KeyLen, FirstPage);
    WriteUInt32LE(Result, LeafCellHeaderSize + KeyLen + 4, UInt32(ValLen));
  end
  else if ValLen > 0 then
    Move(PByte(PChar(AValue))^, Result[LeafCellHeaderSize + KeyLen], ValLen);
end;

function TSuzuneBTree.InsertRec(APageNo: TPageNo; const AKey, AValue: string;
  out ASplitKey: string; out ARightPage: TPageNo): Boolean;
var
  P, Buf: TPageBuffer;
  Kind: TPageKind;
  Cells, LeftCells, RightCells: TCellArray;
  Count, I, Off, ChildPage, NewPage: Int;
  KeyStr, OldKey, PromotedKey, SplitKey2: string;
  Found: Boolean;
  NewCell, PromotedCell: TNodeCellBytes;
  NodeTyp: Byte;
  NewRight, CurrentRight: TPageNo;
  PromotedIndex: Int;
  LeftRightmost: TPageNo;
begin
  Kind := FTx.ReadPage(APageNo, P);
  if Kind <> pkData then
    raise ESuzuneCorruptError.Create('B-tree page is not a data page');
  NodeTyp := NodeType(P);

  if NodeTyp = NodeLeafType then
  begin
    Cells := ExtractCells(P, NodeLeafType);
    Count := Length(Cells);

    I := 0;
    while I < Count do
    begin
      KeyStr := LeafBytesKey(Cells[I]);
      if CompareKeys(KeyStr, AKey) >= 0 then
        Break;
      Inc(I);
    end;
    Found := (I < Count) and (CompareKeys(LeafBytesKey(Cells[I]), AKey) = 0);

    NewCell := MakeLeafCell(AKey, AValue);

    if Found then
    begin
      FreeLeafCellOverflow(Cells[I]);
      Cells[I] := NewCell;
    end
    else
      InsertCell(Cells, I, NewCell);

    if CellsFit(Cells) then
    begin
      BuildNodeFromCells(Buf, APageNo, NodeLeafType, Cells, 0);
      FTx.WritePage(APageNo, Buf);
      Result := False;
      Exit;
    end;

    SplitCellsForFit(Cells, LeftCells, RightCells);
    BuildNodeFromCells(Buf, APageNo, NodeLeafType, LeftCells, 0);
    FTx.WritePage(APageNo, Buf);

    NewPage := FTx.AllocatePage();
    BuildNodeFromCells(Buf, TPageNo(NewPage), NodeLeafType, RightCells, 0);
    FTx.WritePage(TPageNo(NewPage), Buf);

    ASplitKey := LeafBytesKey(RightCells[0]);
    ARightPage := TPageNo(NewPage);
    Result := True;
    Exit;
  end;

  if NodeTyp <> NodeInternalType then
    raise ESuzuneCorruptError.Create('Unknown B-tree node type');

  Cells := ExtractCells(P, NodeInternalType);
  Count := Length(Cells);

  I := 0;
  while I < Count do
  begin
    KeyStr := InternalBytesKey(Cells[I]);
    if CompareKeys(AKey, KeyStr) < 0 then
      Break;
    Inc(I);
  end;

  if I < Count then
    ChildPage := InternalBytesChild(Cells[I])
  else
    ChildPage := NodeRightChild(P);

  if not InsertRec(TPageNo(ChildPage), AKey, AValue, SplitKey2, NewRight) then
  begin
    Result := False;
    Exit;
  end;

  if I = Count then
  begin
    InsertCell(Cells, Count, MakeInternalCell(SplitKey2, TPageNo(ChildPage)));
    CurrentRight := TPageNo(NewRight);
  end
  else
  begin
    OldKey := InternalBytesKey(Cells[I]);
    Cells[I] := MakeInternalCell(SplitKey2, TPageNo(ChildPage));
    InsertCell(Cells, I + 1, MakeInternalCell(OldKey, TPageNo(NewRight)));
    CurrentRight := TPageNo(NodeRightChild(P));
  end;

  if CellsFit(Cells) then
  begin
    BuildNodeFromCells(Buf, APageNo, NodeInternalType, Cells, CurrentRight);
    FTx.WritePage(APageNo, Buf);
    Result := False;
    Exit;
  end;

  SplitInternalCells(Cells, LeftCells, RightCells, PromotedIndex);
  PromotedCell := Cells[PromotedIndex];
  PromotedKey := InternalBytesKey(PromotedCell);
  LeftRightmost := InternalBytesChild(PromotedCell);

  BuildNodeFromCells(Buf, APageNo, NodeInternalType, LeftCells, LeftRightmost);
  FTx.WritePage(APageNo, Buf);

  NewPage := FTx.AllocatePage();
  BuildNodeFromCells(Buf, TPageNo(NewPage), NodeInternalType, RightCells,
    CurrentRight);
  FTx.WritePage(TPageNo(NewPage), Buf);

  ASplitKey := PromotedKey;
  ARightPage := TPageNo(NewPage);
  Result := True;
end;

function TSuzuneBTree.Get(const AKey: string; var AValue: string): Boolean;
var
  PageNo: TPageNo;
  P: TPageBuffer;
  Index: Int;
begin
  Result := FindLeaf(AKey, PageNo, P, Index);
  if not Result then
    Exit(False);
  AValue := ReadLeafValue(P, NodeCellOffset(P, Index));
end;

function TSuzuneBTree.Exists(const AKey: string): Boolean;
var
  PageNo: TPageNo;
  P: TPageBuffer;
  Index: Int;
begin
  Result := FindLeaf(AKey, PageNo, P, Index);
end;

procedure TSuzuneBTree.Put(const AKey, AValue: string);
var
  SplitKey: string;
  RightPage, NewRoot: TPageNo;
  Cells: TCellArray;
  P: TPageBuffer;
begin
  if Length(AKey) > BTreeMaxKeyLength then
    raise ESuzuneError.Create('B-tree key is too large');

  if InsertRec(FRoot, AKey, AValue, SplitKey, RightPage) then
  begin
    NewRoot := FTx.AllocatePage();
    SetLength(Cells, 1);
    Cells[0] := MakeInternalCell(SplitKey, FRoot);
    BuildNodeFromCells(P, NewRoot, NodeInternalType, Cells, RightPage);
    FTx.WritePage(NewRoot, P);
    FRoot := NewRoot;
  end;
end;

function TSuzuneBTree.Delete(const AKey: string): Boolean;
var
  PageNo: TPageNo;
  P: TPageBuffer;
  Index: Int;
  Cells: TCellArray;
begin
  Result := FindLeaf(AKey, PageNo, P, Index);
  if not Result then
    Exit(False);

  Cells := ExtractCells(P, NodeLeafType);
  FreeLeafCellOverflow(Cells[Index]);
  DeleteCell(Cells, Index);
  BuildNodeFromCells(P, PageNo, NodeLeafType, Cells, 0);
  FTx.WritePage(PageNo, P);
end;

procedure TSuzuneBTree.StackPush(APageNo: TPageNo; ANType: Byte; AIndex,
  ACount: Int; ARightChild: TPageNo);
var
  NewCap: Int;
begin
  if FStackCount >= Length(FStack) then
  begin
    NewCap := Length(FStack) * 2 + 8;
    SetLength(FStack, NewCap);
  end;
  FStack[FStackCount].PageNo := APageNo;
  FStack[FStackCount].NodeTyp := ANType;
  FStack[FStackCount].Index := AIndex;
  FStack[FStackCount].Count := ACount;
  FStack[FStackCount].RightChild := ARightChild;
  Inc(FStackCount);
end;

procedure TSuzuneBTree.DescendToLeaf(AChildPage: TPageNo);
var
  NodeNo: TPageNo;
  P: TPageBuffer;
  Kind: TPageKind;
  NType: Byte;
  Count, Off: Int;
begin
  NodeNo := AChildPage;
  while True do
  begin
    Kind := FTx.ReadPage(NodeNo, P);
    if Kind <> pkData then
      raise ESuzuneCorruptError.Create('B-tree page is not a data page');
    NType := NodeType(P);
    Count := NodeCount(P);

    if NType = NodeLeafType then
    begin
      StackPush(NodeNo, NodeLeafType, 0, Count, 0);
      Exit;
    end;

    if NType <> NodeInternalType then
      raise ESuzuneCorruptError.Create('Unknown B-tree node type');

    // We are about to visit child 0, so the next child to visit is 1.
    StackPush(NodeNo, NodeInternalType, 1, Count, NodeRightChild(P));
    if Count = 0 then
      NodeNo := NodeRightChild(P)
    else
    begin
      Off := NodeCellOffset(P, 0);
      NodeNo := InternalPageChild(P, Off);
    end;
  end;
end;

function TSuzuneBTree.StackTopIndex(): Int;
begin
  Result := FStackCount - 1;
end;

function TSuzuneBTree.CountKeys(): Int;
var
  P: TPageBuffer;
  Kind: TPageKind;
  TopIndex, Off, ChildIndex: Int;
  ChildPage: TPageNo;
begin
  Result := 0;
  FStackCount := 0;
  DescendToLeaf(FRoot);
  while FStackCount > 0 do
  begin
    TopIndex := FStackCount - 1;

    if FStack[TopIndex].NodeTyp = NodeLeafType then
    begin
      // DescendToLeaf already read the leaf header and recorded its cell
      // count; counting keys needs no cell payload or overflow reads.
      Inc(Result, FStack[TopIndex].Count);
      Dec(FStackCount);
      Continue;
    end;

    if FStack[TopIndex].Index <= FStack[TopIndex].Count then
    begin
      ChildIndex := FStack[TopIndex].Index;
      FStack[TopIndex].Index := ChildIndex + 1;
      if ChildIndex = FStack[TopIndex].Count then
        ChildPage := FStack[TopIndex].RightChild
      else
      begin
        Kind := FTx.ReadPage(FStack[TopIndex].PageNo, P);
        if Kind <> pkData then
          raise ESuzuneCorruptError.Create('B-tree page is not a data page');
        Off := NodeCellOffset(P, ChildIndex);
        ChildPage := InternalPageChild(P, Off);
      end;
      DescendToLeaf(ChildPage);
      Continue;
    end;

    Dec(FStackCount);
  end;
end;

function TSuzuneBTree.First(out AKey, AValue: string): Boolean;
begin
  FStackCount := 0;
  DescendToLeaf(FRoot);
  Result := Next(AKey, AValue);
end;

function TSuzuneBTree.Next(out AKey, AValue: string): Boolean;
var
  P: TPageBuffer;
  Kind: TPageKind;
  TopIndex, Off, CellIndex, ChildIndex: Int;
  ChildPage: TPageNo;
  KeyStr: string;
begin
  while FStackCount > 0 do
  begin
    TopIndex := FStackCount - 1;

    if FStack[TopIndex].NodeTyp = NodeLeafType then
    begin
      if FStack[TopIndex].Index < FStack[TopIndex].Count then
      begin
        CellIndex := FStack[TopIndex].Index;
        Kind := FTx.ReadPage(FStack[TopIndex].PageNo, P);
        if Kind <> pkData then
          raise ESuzuneCorruptError.Create('B-tree page is not a data page');
        Off := NodeCellOffset(P, CellIndex);
        KeyStr := LeafPageKey(P, Off);
        AValue := ReadLeafValue(P, Off);
        AKey := KeyStr;
        FStack[TopIndex].Index := CellIndex + 1;
        Result := True;
        Exit;
      end;
      Dec(FStackCount);
      Continue;
    end;

    if FStack[TopIndex].Index <= FStack[TopIndex].Count then
    begin
      ChildIndex := FStack[TopIndex].Index;
      FStack[TopIndex].Index := ChildIndex + 1;
      if ChildIndex = FStack[TopIndex].Count then
        ChildPage := FStack[TopIndex].RightChild
      else
      begin
        Kind := FTx.ReadPage(FStack[TopIndex].PageNo, P);
        if Kind <> pkData then
          raise ESuzuneCorruptError.Create('B-tree page is not a data page');
        Off := NodeCellOffset(P, ChildIndex);
        ChildPage := InternalPageChild(P, Off);
      end;
      DescendToLeaf(ChildPage);
      Continue;
    end;

    Dec(FStackCount);
  end;
  Result := False;
end;

function TSuzuneBTree.SeekInternal(const AKey: string; AStrict: Boolean;
  out AKeyFound, AValueFound: string): Boolean;
var
  NodeNo, Child: TPageNo;
  P: TPageBuffer;
  Kind: TPageKind;
  NType: Byte;
  Count, I, J, Off, Cmp: Int;
  KeyStr: string;
begin
  FStackCount := 0;
  NodeNo := FRoot;
  while True do
  begin
    Kind := FTx.ReadPage(NodeNo, P);
    if Kind <> pkData then
      raise ESuzuneCorruptError.Create('B-tree page is not a data page');
    NType := NodeType(P);
    Count := NodeCount(P);

    if NType = NodeLeafType then
    begin
      J := 0;
      while J < Count do
      begin
        Off := NodeCellOffset(P, J);
        KeyStr := LeafPageKey(P, Off);
        Cmp := CompareKeys(KeyStr, AKey);
        if Cmp > 0 then
          Break;
        if (Cmp = 0) and not AStrict then
          Break;
        Inc(J);
      end;
      StackPush(NodeNo, NodeLeafType, J, Count, 0);
      Result := Next(AKeyFound, AValueFound);
      Exit;
    end;

    if NType <> NodeInternalType then
      raise ESuzuneCorruptError.Create('Unknown B-tree node type');

    I := 0;
    while I < Count do
    begin
      Off := NodeCellOffset(P, I);
      KeyStr := InternalPageKey(P, Off);
      if CompareKeys(AKey, KeyStr) < 0 then
        Break;
      Inc(I);
    end;

    if I < Count then
    begin
      Off := NodeCellOffset(P, I);
      Child := InternalPageChild(P, Off);
    end
    else
      Child := NodeRightChild(P);

    if Child = 0 then
      raise ESuzuneCorruptError.Create('B-tree internal node has no child');

    // After the selected child is exhausted, continue with child I + 1.
    StackPush(NodeNo, NodeInternalType, I + 1, Count, NodeRightChild(P));
    NodeNo := Child;
  end;
end;

function TSuzuneBTree.SeekGE(const AKey: string; out AKeyFound,
  AValueFound: string): Boolean;
begin
  Result := SeekInternal(AKey, False, AKeyFound, AValueFound);
end;

function TSuzuneBTree.SeekGT(const AKey: string; out AKeyFound,
  AValueFound: string): Boolean;
begin
  Result := SeekInternal(AKey, True, AKeyFound, AValueFound);
end;

{ ---- overflow ------------------------------------------------------------- }

function TSuzuneBTree.WriteOverflow(const AValue: string): TPageNo;
var
  Len, ChunkCount, I, Pos, ChunkLen: Int;
  Pages: array of TPageNo;
  Payload: TPagePayload;
  Buf: TPageBuffer;
  Src: PByte;
  NextPage: TPageNo;
begin
  Len := Length(AValue);
  if Len = 0 then
    Exit(0);

  ChunkCount := (Len + OverflowChunkSize - 1) div OverflowChunkSize;
  SetLength(Pages, ChunkCount);
  for I := 0 to ChunkCount - 1 do
    Pages[I] := FTx.AllocatePage();

  Src := PByte(PChar(AValue));
  for I := 0 to ChunkCount - 1 do
  begin
    Pos := I * OverflowChunkSize;
    ChunkLen := Len - Pos;
    if ChunkLen > OverflowChunkSize then
      ChunkLen := OverflowChunkSize;

    FillByte(Payload, SizeOf(Payload), 0);
    if I < ChunkCount - 1 then
      NextPage := Pages[I + 1]
    else
      NextPage := 0;
    WriteUInt32LE(Payload, 0, NextPage);
    WriteUInt16LE(Payload, 4, UInt16(ChunkLen));
    if ChunkLen > 0 then
      Move((Src + Pos)^, Payload[OverflowPageHeaderSize], ChunkLen);

    MakeDataPage(Buf, Pages[I], Payload);
    FTx.WritePage(Pages[I], Buf);
  end;

  Result := Pages[0];
end;

procedure TSuzuneBTree.ReadOverflow(AFirstPage: TPageNo; ATotalLen: UInt32;
  var AValue: string);
var
  Buf: TPageBuffer;
  Payload: TPagePayload;
  PageNo, NextPage: TPageNo;
  ChunkLen, Pos, PagesRead, MaxPages: Int;
  Total: Int;
  Dst: PByte;
begin
  Total := Int(ATotalLen);
  SetLength(AValue, Total);
  Dst := PByte(PChar(AValue));
  Pos := 0;
  PagesRead := 0;
  MaxPages := (Total div OverflowChunkSize) + 2;
  PageNo := AFirstPage;

  while PageNo <> 0 do
  begin
    Inc(PagesRead);
    if PagesRead > MaxPages then
      raise ESuzuneCorruptError.Create('Overflow chain is longer than expected');

    FTx.ReadPage(PageNo, Buf);
    ExtractPayload(Buf, Payload);
    NextPage := ReadUInt32LE(Payload, 0);
    ChunkLen := ReadUInt16LE(Payload, 4);

    if (ChunkLen > OverflowChunkSize) or (Pos + ChunkLen > Total) then
      raise ESuzuneCorruptError.Create('Overflow chain is corrupt');

    if ChunkLen > 0 then
      Move(Payload[OverflowPageHeaderSize], (Dst + Pos)^, ChunkLen);
    Inc(Pos, ChunkLen);
    PageNo := NextPage;
  end;

  if Pos <> Total then
    raise ESuzuneCorruptError.Create('Overflow chain is incomplete');
end;

procedure TSuzuneBTree.FreeOverflow(AFirstPage: TPageNo);
var
  Buf: TPageBuffer;
  Payload: TPagePayload;
  PageNo, NextPage: TPageNo;
begin
  PageNo := AFirstPage;
  while PageNo <> 0 do
  begin
    FTx.ReadPage(PageNo, Buf);
    ExtractPayload(Buf, Payload);
    NextPage := ReadUInt32LE(Payload, 0);
    FTx.FreePage(PageNo);
    PageNo := NextPage;
  end;
end;

procedure TSuzuneBTree.FreeLeafCellOverflow(const ACell: TNodeCellBytes);
var
  FirstPage: TPageNo;
begin
  if not LeafBytesIsOverflow(ACell) then
    Exit;
  FirstPage := LeafBytesOverflowPage(ACell);
  if FirstPage <> 0 then
    FreeOverflow(FirstPage);
end;

procedure TSuzuneBTree.FreeNode(APageNo: TPageNo);
var
  P: TPageBuffer;
  NType: Byte;
  Count, I, Off: Int;
  Cells: TCellArray;
  RightChild: TPageNo;
begin
  FTx.ReadPage(APageNo, P);
  NType := NodeType(P);

  if NType = NodeLeafType then
  begin
    Cells := ExtractCells(P, NodeLeafType);
    for I := 0 to High(Cells) do
      FreeLeafCellOverflow(Cells[I]);
  end
  else if NType = NodeInternalType then
  begin
    Count := NodeCount(P);
    for I := 0 to Count - 1 do
    begin
      Off := NodeCellOffset(P, I);
      FreeNode(InternalPageChild(P, Off));
    end;
    RightChild := NodeRightChild(P);
    if RightChild <> 0 then
      FreeNode(RightChild);
  end
  else
    raise ESuzuneCorruptError.Create('Unknown B-tree node type');

  FTx.FreePage(APageNo);
end;

procedure TSuzuneBTree.FreeTree();
begin
  if FRoot <> 0 then
  begin
    FreeNode(FRoot);
    FRoot := 0;
  end;
  FStackCount := 0;
end;

end.
