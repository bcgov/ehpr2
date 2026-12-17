import * as dotenv from 'dotenv';
import { DataSource } from 'typeorm';
import { DatabaseNamingStrategy } from './database/database.naming-strategy';
import { join } from 'path';
import { readFileSync } from 'fs';
import { PostgresConnectionOptions } from 'typeorm/driver/postgres/PostgresConnectionOptions';

dotenv.config();
// Check typeORM documentation for more information.

// DB_SSL controls the database connection encryption:
//   off (default) - plain connection, as before (local development)
//   require       - encrypted, server certificate not verified
//   verify        - encrypted, certificate verified against the bundled RDS CA bundle
const sslOptions = (): PostgresConnectionOptions['ssl'] => {
  switch (process.env.DB_SSL) {
    case 'require':
      return { rejectUnauthorized: false };
    case 'verify':
      return {
        rejectUnauthorized: true,
        ca: readFileSync(join(__dirname, 'database/certs/rds-global-bundle.pem'), 'utf8'),
      };
    default:
      return false;
  }
};

export const config: PostgresConnectionOptions = {
  host: process.env.POSTGRES_HOST,
  type: 'postgres',
  port: +(process.env.POSTGRES_PORT || 5432),
  connectTimeoutMS: 5000,
  username: process.env.POSTGRES_USERNAME,
  password: process.env.POSTGRES_PASSWORD,
  database: process.env.POSTGRES_DATABASE,
  ssl: sslOptions(),
  entities: [join(__dirname, '**/*.entity.{ts,js}')],
  migrations: [join(__dirname, './migration/*.{ts,js}')],
  synchronize: false,
  migrationsRun: true,
  namingStrategy: new DatabaseNamingStrategy(),
  logging: true,
};

export default new DataSource(config);
