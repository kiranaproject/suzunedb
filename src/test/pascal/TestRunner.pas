program TestRunner;

// Test runner for SuzuDB.

uses
  SysUtils, Classes, IO.Channels,
  blaise.testing, blaise.testing.runner.text,
  Suzune.Test,
  Suzune.Pager.Test,
  Suzune.Database.Test,
  Suzune.BTree.Test,
  Suzune.Table.Test,
  Suzune.Document.Test,
  Suzune.Query.Test,
  Suzune.Index.Test,
  Suzune.Online.Test,
  Suzune.Environment.Test,
  Suzune.Statement.Test,
  Suzune.Cache.Test,
  Suzune.Polish.Test;

// Test-only helper modes used by the cross-process advisory lock tests.
// The normal invocation has no helper arguments and runs the whole suite.
// Helper exits: 0 lock acquired/held and released cleanly; 3 the requested
// lock was already held by another process; 4 an unexpected error occurred.

function TryFileLockHelper(const APath: string; AExclusive: Boolean): Int;
var
  Ch: TFileChannel;
begin
  try
    // Shared lock requests open the file read-only, matching a read-only
    // environment; exclusive requests need a writable descriptor.
    if AExclusive then
      Ch := TFileChannel.Create(APath, caReadWrite, cdOpenExisting)
    else
      Ch := TFileChannel.Create(APath, caRead, cdOpenExisting);
    try
      if Ch.TryLock(AExclusive) then
        Result := 0
      else
        Result := 3;   // held by the parent process
    finally
      Ch.Close();
    end;
  except
    Result := 4;
  end;
end;

// Hold an exclusive lock until the parent creates ARelease, or until
// ATimeoutMs elapses. AMarker is created once the lock is held so the parent
// knows when it is safe to probe; ARelease is the handshake that ends the
// hold, avoiding a fixed sleep that could expire before the parent probes.
function HoldFileLockHelper(const APath, AMarker, ARelease: string;
  ATimeoutMs: Int): Int;
var
  Ch, Marker: TFileChannel;
  Sleep: TEvent;
  Elapsed: Int;
begin
  Result := 0;
  try
    if FileExists(ARelease) then
      DeleteFile(ARelease);
    Ch := TFileChannel.Create(APath, caReadWrite, cdOpenExisting);
    try
      if not Ch.TryLock(True) then
      begin
        Result := 3;
        Exit;
      end;
      Marker := TFileChannel.Create(AMarker, caReadWrite, cdOpenOrCreate);
      Marker.Close();
      Sleep := TEvent.Create(True, False);
      Elapsed := 0;
      while (not FileExists(ARelease)) and (Elapsed < ATimeoutMs) do
      begin
        Sleep.WaitFor(10);
        Inc(Elapsed, 10);
      end;
      Ch.Unlock();
    finally
      Ch.Close();
    end;
  except
    Result := 4;
  end;
end;

begin
  if (ParamCount() >= 3) and (ParamStr(1) = '--try-file-lock') then
    Halt(TryFileLockHelper(ParamStr(2), StrToIntDef(ParamStr(3), 1) <> 0));
  if (ParamCount() >= 5) and (ParamStr(1) = '--hold-file-lock') then
    Halt(HoldFileLockHelper(ParamStr(2), ParamStr(3), ParamStr(4),
      StrToIntDef(ParamStr(5), 10000)));
  Halt(RunAll());
end.
