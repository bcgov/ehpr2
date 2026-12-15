// One-off data restore. Runs inside the VPC so it can reach Aurora.
// Input: a data-only plain SQL file (pg_restore --data-only -f) staged in S3.
//   { "action": "counts" }
//   { "action": "restore", "key": "restore/ehpr-data.sql", "truncate": true }
import { readFileSync } from 'node:fs';
import pg from 'pg';
import { from as copyFrom } from 'pg-copy-streams';
import { pipeline } from 'node:stream/promises';
import { Readable } from 'node:stream';
import { S3Client, GetObjectCommand } from '@aws-sdk/client-s3';

const TABLES = ['health_authorities', 'user', 'mass_email_record', 'submission'];

const connect = async () => {
  const client = new pg.Client({
    host: process.env.POSTGRES_HOST,
    port: 5432,
    user: process.env.POSTGRES_USERNAME,
    password: process.env.POSTGRES_PASSWORD,
    database: process.env.POSTGRES_DATABASE,
    ssl: { ca: readFileSync('./rds-global-bundle.pem', 'utf8'), rejectUnauthorized: true },
  });
  await client.connect();
  return client;
};

const counts = async client => {
  const out = {};
  for (const t of TABLES)
    out[t] = +(await client.query(`SELECT count(*) FROM public."${t}"`)).rows[0].count;
  return out;
};

export const handler = async event => {
  const client = await connect();
  try {
    if (event.action === 'counts') return await counts(client);
    if (event.action !== 'restore') throw new Error('unknown action');

    const body = await new S3Client({}).send(
      new GetObjectCommand({ Bucket: process.env.RESTORE_BUCKET, Key: event.key }),
    );
    const lines = (await body.Body.transformToString()).split('\n');

    const before = await counts(client);
    if (!event.truncate && Object.values(before).some(n => n > 0)) {
      throw new Error(`target not empty ${JSON.stringify(before)}; pass truncate:true to replace`);
    }

    await client.query('BEGIN');
    if (event.truncate) {
      await client.query(
        `TRUNCATE ${TABLES.map(t => `public."${t}"`).join(', ')} RESTART IDENTITY CASCADE`,
      );
    }
    let stmt = '';
    for (let i = 0; i < lines.length; i++) {
      const line = lines[i];
      if (/^COPY .* FROM stdin;$/.test(line)) {
        const rows = [];
        for (i++; lines[i] !== '\\.'; i++) rows.push(lines[i]);
        const stream = client.query(copyFrom(line.replace(/;$/, '')));
        await pipeline(Readable.from([rows.join('\n') + '\n']), stream);
        continue;
      }
      if (
        !line.trim() ||
        line.startsWith('--') ||
        line.startsWith('SET transaction_timeout') ||
        line.startsWith('\\restrict') ||
        line.startsWith('\\unrestrict')
      )
        continue;
      stmt += line + '\n';
      if (line.endsWith(';')) {
        await client.query(stmt);
        stmt = '';
      }
    }
    await client.query('COMMIT');
    return { before, after: await counts(client) };
  } catch (e) {
    await client.query('ROLLBACK').catch(() => {});
    throw e;
  } finally {
    await client.end();
  }
};
