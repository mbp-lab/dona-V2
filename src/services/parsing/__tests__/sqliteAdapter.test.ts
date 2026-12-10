import { describe, expect, it } from "@jest/globals";
import fs from "fs";
import path from "path";
import initSqlJs from "sql.js";

import { disableWalMode } from "@services/parsing/imessage/sqliteAdapter";

const fixturePath = path.join(__dirname, "..", "..", "..", "..", "test_data", "imessage", "valid_data.db");

const readFixture = (): ArrayBuffer => {
  const data = fs.readFileSync(fixturePath);
  return data.buffer.slice(data.byteOffset, data.byteOffset + data.byteLength) as ArrayBuffer;
};

// Bytes 18 and 19 of the SQLite header are the file format versions: 1 = rollback journal, 2 = WAL
const versionBytes = (buffer: ArrayBuffer) => Array.from(new Uint8Array(buffer, 18, 2));

describe("disableWalMode", () => {
  it("marks a WAL database as a rollback-journal database", () => {
    const buffer = readFixture();
    new Uint8Array(buffer, 18, 2).set([2, 2]);

    expect(versionBytes(disableWalMode(buffer))).toEqual([1, 1]);
  });

  it("keeps the content of the database readable", async () => {
    const original = readFixture();
    const walBuffer = readFixture();
    new Uint8Array(walBuffer, 18, 2).set([2, 2]);

    const converted = new Uint8Array(disableWalMode(walBuffer));
    expect(converted).toEqual(new Uint8Array(original));

    const SQL = await initSqlJs();
    const db = new SQL.Database(converted);
    expect(db.exec("SELECT count(*) FROM message")[0].values[0][0]).toBeGreaterThan(0);
    db.close();
  });

  it("leaves rollback-journal databases unchanged", () => {
    const buffer = readFixture();
    const before = new Uint8Array(buffer.slice(0));

    expect(new Uint8Array(disableWalMode(buffer))).toEqual(before);
  });

  it("leaves files too short to be a database unchanged", () => {
    const buffer = new Uint8Array([2, 2, 2]).buffer;

    expect(Array.from(new Uint8Array(disableWalMode(buffer)))).toEqual([2, 2, 2]);
  });
});
