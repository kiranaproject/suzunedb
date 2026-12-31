unit Suzune.Errors;

// Suzune.Errors
// =============
// Stable exception hierarchy for the SuzuDB library. Callers can catch
// ESuzuneError for any first-party failure.

interface

uses
  SysUtils;

type
  // Base class for every SuzuDB error.
  ESuzuneError = class(Exception);

  // The database file or a page failed validation (magic, checksum, layout).
  ESuzuneCorruptError = class(ESuzuneError);

  // A page number is outside the database or otherwise invalid.
  ESuzunePageError = class(ESuzuneError);

  // The operation is not allowed on the current database connection state.
  ESuzuneStateError = class(ESuzuneError);

  // A writer lock, file lock, or other busy resource was not acquired
  // before the connection's busy timeout expired.
  ESuzuneBusyError = class(ESuzuneStateError);

  // A feature is deliberately not implemented yet.
  ESuzuneNotSupported = class(ESuzuneError);

  // A write would violate a unique secondary index.
  ESuzuneDuplicateKeyError = class(ESuzuneError);

implementation

end.
