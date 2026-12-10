/**
 * Database adapter interface for SQLite operations
 * This allows us to swap implementations between wa-sqlite (browser) and sql.js (tests)
 */

export interface SQLiteAdapter {
  open(file: File): Promise<void>;
  close(): Promise<void>;
  query(sql: string): Promise<any[]>;
}

export interface SQLiteRow {
  [key: string]: any;
}

/**
 * Marks a database that uses write-ahead logging (WAL), like chat.db on macOS, as a rollback-journal
 * database, by setting the file format version bytes 18 and 19 of its header from 2 to 1.
 * In-memory VFSs without shared memory cannot open WAL databases ("unable to open database file").
 * Only the main file is uploaded, not its -wal file, so its content is read the same either way.
 */
export function disableWalMode(fileBuffer: ArrayBuffer): ArrayBuffer {
  if (fileBuffer.byteLength < 100) return fileBuffer;

  const versionBytes = new Uint8Array(fileBuffer, 18, 2);
  if (versionBytes[0] === 2 && versionBytes[1] === 2) {
    versionBytes[0] = 1;
    versionBytes[1] = 1;
  }
  return fileBuffer;
}
