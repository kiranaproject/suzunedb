unit Suzune.Test;

// Tests for the SuzuDB public identity unit.

interface

uses
  blaise.testing, Suzune;

type
  TSuzuneTest = class(TTestCase)
  published
    procedure TestName();
    procedure TestVersion();
  end;

implementation

procedure TSuzuneTest.TestName();
begin
  AssertEquals('library name', 'SuzuneDB', SuzuneDBName);
end;

procedure TSuzuneTest.TestVersion();
begin
  AssertEquals('library version', '0.0.1', SuzuneDBVersion);
end;

initialization
  RegisterTest(TSuzuneTest);

end.
