/*
* Copyright (c) 2023 Hunan OpenValley Digital Industry Development Co., Ltd.
* Licensed under the Apache License, Version 2.0 (the "License");
* you may not use this file except in compliance with the License.
* You may obtain a copy of the License at
*
*     http://www.apache.org/licenses/LICENSE-2.0
*
* Unless required by applicable law or agreed to in writing, software
* distributed under the License is distributed on an "AS IS" BASIS,
* WITHOUT WARRANTIES OR CONDITIONS OF ANY KIND, either express or implied.
* See the License for the specific language governing permissions and
* limitations under the License.
*/

import { Operation } from './operation/Operation';
import { relationalStore } from '@kit.ArkData';
import { Tools } from './Tools';
import { BusinessError } from '@kit.BasicServicesKit';
import { Constant } from './Constant';

/**
 * 每个 Handler 都要实现 match + execute
 */
export interface ISqlHandler {
  /**
   * 如果能处理此 SQL，就返回 true
   * @param sql SQL 语句
   * @returns true 表示能处理此 SQL，false 表示不能处理
   */
  match(sql: string): boolean;

  /**
   * 执行逻辑，返回是否执行成功
   * @param sql SQL 语句
   * @param operation 操作对象
   * @param db 数据库实例
   * @returns 执行成功返回 true，失败返回 false
   */
  execute( sql: string, operation: Operation, db: relationalStore.RdbStore): Promise<boolean> | boolean;

  /**
   * 默认 false，表示不走后处理；某些 Handler 可以覆盖为 true
   * @returns 是否需要后处理
   */
  get needsPostProcess(): boolean;
}

/**
 * 抽象 Handler，提供默认 no-op 实现
 */
abstract class BaseSqlHandler implements ISqlHandler {
  match(sql: string): boolean {
    return false;
  }

  execute(sql: string, operation: Operation, db: relationalStore.RdbStore): Promise<boolean> | boolean {
    return false;
  }

  get needsPostProcess(): boolean {
    return false;
  }
}

/**
 * 事务开始
 */
export class BeginImmediateHandler extends BaseSqlHandler {
  match(sql: string) {
    const upperSql = sql.toUpperCase();
    return upperSql === Constant.SQL_BEGIN_IMMEDIATE || 
           upperSql === Constant.SQL_BEGIN_IMMEDIATE + ' TRANSACTION';
  }

  execute(_sql: string, operation: Operation, db: relationalStore.RdbStore): boolean {
    db.beginTransaction();
    return true;
  }

  get needsPostProcess(): boolean {
    return true;
  }
}

/**
 * 默认(DEFERRED)事务开始
 *
 * drift / sqflite 默认下发 `BEGIN TRANSACTION`(即 DEFERRED),之前只识别
 * IMMEDIATE / EXCLUSIVE,纯 BEGIN 落到通用 executeSql,relationalStore 不认 raw
 * 事务控制语句 → syntax error,事务开不了。这里补齐 DEFERRED 变体,与
 * BeginImmediateHandler 一样映射到 db.beginTransaction()。
 */
export class BeginDeferredHandler extends BaseSqlHandler {
  match(sql: string) {
    const upperSql = sql.toUpperCase();
    return upperSql === Constant.SQL_BEGIN ||
           upperSql === Constant.SQL_BEGIN + ' TRANSACTION' ||
           upperSql === Constant.SQL_BEGIN_DEFERRED ||
           upperSql === Constant.SQL_BEGIN_DEFERRED + ' TRANSACTION';
  }

  execute(_sql: string, operation: Operation, db: relationalStore.RdbStore): boolean {
    db.beginTransaction();
    return true;
  }

  get needsPostProcess(): boolean {
    return true;
  }
}

/**
 * 提交事务
 */
export class CommitHandler extends BaseSqlHandler {
  match(sql: string) {
    const upperSql = sql.toUpperCase();
    // drift 默认下发 `COMMIT TRANSACTION`(带后缀),旧版只认 `COMMIT` → 事务提交不了
    return upperSql === Constant.SQL_COMMIT ||
           upperSql === Constant.SQL_COMMIT + ' TRANSACTION';
  }

  execute(sql: string, operation: Operation, db: relationalStore.RdbStore) {
    db.commit();
    return true;
  }

  get needsPostProcess(): boolean {
    return true;
  }
}

/**
 * 回滚事务
 */
export class RollbackHandler extends BaseSqlHandler {
  match(sql: string) {
    const upperSql = sql.toUpperCase();
    // drift 默认下发 `ROLLBACK TRANSACTION`(带后缀),旧版只认 `ROLLBACK` → 回滚失败
    return upperSql === Constant.SQL_ROLLBACK ||
           upperSql === Constant.SQL_ROLLBACK + ' TRANSACTION';
  }

  execute(sql: string, operation: Operation, db: relationalStore.RdbStore) {
    try {
      db.rollBack();
      return true;
    } catch (err) {
      return true; 
    }
  }

  get needsPostProcess(): boolean {
    return true;
  }
}

/**
 * BEGIN EXCLUSIVE
 */
export class BeginExclusiveHandler extends BaseSqlHandler {
  match(sql: string) {
    const upperSql = sql.toUpperCase();
    return upperSql === Constant.SQL_BEGIN_EXCLUSIVE || 
           upperSql === Constant.SQL_BEGIN_EXCLUSIVE + ' TRANSACTION';
  }
  execute(_sql: string, operation: Operation, db: relationalStore.RdbStore) {
    // relationalStore 没有独立的 EXCLUSIVE 模式,统一映射到 beginTransaction();
    // 之前这里只 return true 不真开事务 → 写入 autocommit、后续 COMMIT 无活动事务抛错
    db.beginTransaction();
    return true;
  }
  get needsPostProcess(): boolean {
    return true;
  }
}

/// ATTACH
export class AttachHandler extends BaseSqlHandler {
  match(sql: string) {
    return Tools.startsWithIgnoreCase(sql, Constant.SQL_ATTACH);
  }
  execute(sql: string, operation: Operation, db: relationalStore.RdbStore) {
    return this.handleAttach(db, sql, operation);
  }

  private async handleAttach(db: relationalStore.RdbStore, sql: string, operation: Operation): Promise<boolean> {
    const sqlArguments: string[] | undefined = operation.getArgument(Constant.PARAM_SQL_ARGUMENTS);

    const exprPattern = /attach\s+(?:database\s+)?([^\s;]+?)(?:\s+as\s+)/i;
    const exprMatch = sql.match(exprPattern);
    let fullPath: string = '';
    if (exprMatch) {
      fullPath = ((exprMatch[1].trim() == '?') ? sqlArguments![0] : exprMatch[1].trim());
      // 移除路径两边的引号 (单引号或双引号)
      fullPath = fullPath.replace(/^['"]|['"]$/g, '');
    }

    const schemaPattern = /\s+as\s+([^\s;]+)/i;
    const schemaMatch = sql.match(schemaPattern);
    let attachName: string = '';
    if (schemaMatch) {
      attachName = ((schemaMatch[1].trim() == '?') ? (sqlArguments![sqlArguments!.length - 1]) : schemaMatch[1].trim());
      // 移除 schema 名称两边的引号
      attachName = attachName.replace(/^['"]|['"]$/g, '');
    }

    try {
      await db.attach(fullPath, attachName);
      operation.success(null);
      return true;
    } catch (err) {
      const error = err as BusinessError;
      operation.error(Constant.SQLITE_ERROR, `attach failed, error code: ${error.code}. message is ${error.message}`, '');
      return false;
    }
  }
}

/// DETACH
export class DetachHandler extends BaseSqlHandler {
  match(sql: string) {
    return Tools.startsWithIgnoreCase(sql, Constant.SQL_DETACH);
  }
  execute(sql: string, operation: Operation, db: relationalStore.RdbStore) {
    return this.handleDetach(db, sql, operation);
  }

  private async handleDetach(db: relationalStore.RdbStore, sql: string, operation: Operation): Promise<boolean> {
    const sqlArguments: string[] | undefined = operation.getArgument(Constant.PARAM_SQL_ARGUMENTS);

    const schemaPattern = /detach\s+(?:database\s+)?([^\s;]+)/i;
    const schemaMatch = sql.match(schemaPattern);
    let attachName: string = '';
    if (schemaMatch) {
      attachName = ((schemaMatch[1].trim() == '?') ? (sqlArguments![0]) : schemaMatch[1].trim());
    }

    try {
      await db.detach(attachName);
      operation.success(null);
      return true;
    } catch (err) {
      const error = err as BusinessError;
      operation.error(Constant.SQLITE_ERROR, `detach failed, error code: ${error.code}. message is ${error.message}`, '');
      return false;
    }
  }
}