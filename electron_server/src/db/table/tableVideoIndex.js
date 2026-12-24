const knexUtil = require('../knexUtil');
const dbUtil = require('../dbUtil');
const Logger = require('../../utils/logger');

class tableVideoIndex {
  constructor() {
    this.tableName = 'video_index';
  }

  async createTable(connection = null) {
    const knex = connection && connection.knex ? connection.knex : knexUtil.getInstance(dbUtil.DB_PATHS.VIDEO_DB);
    const tableExists = await knex.schema.hasTable(this.tableName);
    if (!tableExists) {
      await knex.schema.createTable(this.tableName, table => {
        table.increments('id').primary();
        table.string('path').notNullable();
        table.string('filename').notNullable();
        table.string('filename_fl').defaultTo('');
        table.string('ext').defaultTo('');
        table.integer('is_file').notNullable().defaultTo(1);
        table.string('file_hash').defaultTo('');
        table.string('play_rel_path').defaultTo('');
        table.string('nfo_name').defaultTo('');
        table.string('nfo_name_fl').defaultTo('');
        table.string('media_type').defaultTo('');
        table.integer('season_count').notNullable().defaultTo(0);
        table.integer('episod_count').notNullable().defaultTo(0);
        table.integer('size').notNullable().defaultTo(0);
        table.integer('width').notNullable().defaultTo(0);
        table.integer('height').notNullable().defaultTo(0);
        table.integer('duration').notNullable().defaultTo(0);
        table.text('nfo_alias').defaultTo('');
        table.text('nfo_tags').defaultTo('');
        table.text('nfo_regions').defaultTo('');
        table.text('nfo_language').defaultTo('');
        table.string('nfo_imdb_id').defaultTo('');
        table.text('nfo_genres').defaultTo('');
        table.date('nfo_release_date');
        table.text('nfo_storyline').defaultTo('');
        table.float('nfo_score').notNullable().defaultTo(0);
        table.integer('nfo_year').notNullable().defaultTo(0);
        table.text('nfo_actor').defaultTo('');
        table.text('nfo_director').defaultTo('');
        table.text('poster_path').defaultTo(''); //海报路径
        table.text('fanart_path').defaultTo(''); //横版海报图路径
        table.text('logo_path').defaultTo(''); //logo图路径
        table.text('nfo_actor_json').defaultTo('[]');
        table.text('nfo_director_json').defaultTo('[]');
        table.integer('open_skip_start_sec').notNullable().defaultTo(0);
        table.integer('open_skip_end_sec').notNullable().defaultTo(0);
        // 片尾开始秒，0 表示未设置片尾
        table.integer('open_skip_outro_start_sec').notNullable().defaultTo(0);
        table.integer('nfo_get_state').notNullable().defaultTo(0);
        table.integer('gen_subtitle_vtt').notNullable().defaultTo(0);
        table.integer('gen_tiny').notNullable().defaultTo(0);
        table.integer('episod_num').notNullable().defaultTo(0);
        table.timestamp('create_time').defaultTo(knex.fn.now());
        table.timestamp('view_time');
      });
      Logger.info(`✅ Table ${this.tableName} created`);
    } else {
      const result = await knex.raw(`PRAGMA table_info(${this.tableName})`).catch(() => []);
      const rows = Array.isArray(result) ? result : result?.rows || [];
      const colNames = new Set((rows || []).map(r => (r && r.name ? String(r.name) : '')).filter(Boolean));
      const addColumn = async (name, sqlType) => {
        if (colNames.has(name)) return;
        await knex.raw(`ALTER TABLE ${this.tableName} ADD COLUMN ${name} ${sqlType}`);
        Logger.info(`✅ Added ${name} column to table ${this.tableName}`);
      };
      await addColumn('play_rel_path', "TEXT DEFAULT ''");
      await addColumn('gen_subtitle_vtt', 'INTEGER NOT NULL DEFAULT 0');
      // 片尾开始秒：老库补列，默认 0
      await addColumn('open_skip_outro_start_sec', 'INTEGER NOT NULL DEFAULT 0');
    }
  }

  async createIndexes(connection = null) {
    const knex = connection && connection.knex ? connection.knex : knexUtil.getInstance(dbUtil.DB_PATHS.VIDEO_DB);
    const existingIndexes = await knex.raw(`SELECT name FROM sqlite_master WHERE type='index' AND tbl_name='${this.tableName}'`);
    const indexNames = Array.isArray(existingIndexes) ? existingIndexes.map(row => row.name) : (existingIndexes?.rows || []).map(row => row.name);

    let schemaChanged = false;

    // 旧版 (path, filename, media_type, X) 复合索引：前导列非等值条件时用不上，
    // TEXT 尾列索引零收益且拖慢扫描写入，统一删除
    const legacyIndexes = [
      'idx_video_index_path_filename_media_type_create_time',
      'idx_video_index_path_filename_media_type_view_time',
      'idx_video_index_path_filename_media_type_nfo_regions',
      'idx_video_index_path_filename_media_type_nfo_language',
      'idx_video_index_path_filename_media_type_nfo_genres',
      'idx_video_index_path_filename_media_type_nfo_release_date',
      'idx_video_index_path_filename_media_type_nfo_score',
      'idx_video_index_path_filename_media_type_nfo_director',
      'idx_video_index_path_filename_media_type_nfo_actor',
    ];
    for (const name of legacyIndexes) {
      if (indexNames.includes(name)) {
        await knex.raw(`DROP INDEX IF EXISTS ${name}`);
        schemaChanged = true;
        Logger.info(`✅ Dropped legacy index ${name} on table ${this.tableName}`);
      }
    }

    // media_type 前导：列表/首页只取 movie/tv/season/bdmv/video_ts，
    // 可跳过占大头的 episod 行，并直接服务对应排序
    const targetIndexes = [
      { columns: ['path', 'filename'], name: 'uidx_video_index_path_filename', unique: true },

      { columns: ['media_type', 'create_time'], name: 'idx_video_index_media_type_create_time', unique: false },
      { columns: ['media_type', 'id'], name: 'idx_video_index_media_type_id', unique: false },
      { columns: ['media_type', 'nfo_year'], name: 'idx_video_index_media_type_nfo_year', unique: false },
      { columns: ['media_type', 'nfo_score'], name: 'idx_video_index_media_type_nfo_score', unique: false },
      { columns: ['media_type', 'view_time'], name: 'idx_video_index_media_type_view_time', unique: false },
      { columns: ['path', 'media_type', 'episod_num'], name: 'idx_video_index_path_media_type_episod_num', unique: false },
      { columns: ['nfo_name_fl'], name: 'idx_video_index_nfo_name_fl', unique: false },
      { columns: ['filename_fl'], name: 'idx_video_index_filename_fl', unique: false },
    ];

    for (const index of targetIndexes) {
      if (!indexNames.includes(index.name)) {
        await knex.schema.alterTable(this.tableName, table => {
          if (index.unique) {
            table.unique(index.columns, index.name);
          } else {
            table.index(index.columns, index.name);
          }
        });
        Logger.info(`✅ Created index ${index.name} on table ${this.tableName}`);
        schemaChanged = true;
      }
    }

    // file_hash 服务播放历史关联与播放详情的直接等值查询。
    // 不能使用带 WHERE 的部分索引：等值绑定无法让 SQLite 判定其满足索引谓词，
    // 会导致播放详情每次全表扫描；旧版本已建过部分索引的库需重建。
    const fileHashIndexName = 'idx_video_index_file_hash';
    const fileHashIndexResult = await knex.raw("SELECT sql FROM sqlite_master WHERE type='index' AND name=?", [fileHashIndexName]);
    const fileHashIndexRows = Array.isArray(fileHashIndexResult) ? fileHashIndexResult : fileHashIndexResult?.rows || [];
    const fileHashIndexSql = fileHashIndexRows[0] && fileHashIndexRows[0].sql ? String(fileHashIndexRows[0].sql) : '';
    if (fileHashIndexRows.length === 0) {
      schemaChanged = true;
    } else if (/\bWHERE\b/i.test(fileHashIndexSql)) {
      await knex.raw(`DROP INDEX IF EXISTS ${fileHashIndexName}`);
      schemaChanged = true;
      Logger.info(`✅ Dropped partial index ${fileHashIndexName} on table ${this.tableName}`);
    }
    await knex.raw(`CREATE INDEX IF NOT EXISTS ${fileHashIndexName} ON ${this.tableName}(file_hash)`);

    // 索引结构变化后刷新统计信息，避免规划器选错索引
    if (schemaChanged) {
      await knex.raw('ANALYZE');
      Logger.info(`✅ Analyzed statistics after index changes on table ${this.tableName}`);
    }

    await this.createTriggers({ knex });
  }

  async createTriggers(connection = null) {
    const knex = connection && connection.knex ? connection.knex : knexUtil.getInstance(dbUtil.DB_PATHS.VIDEO_DB);
    const triggers = [
      {
        name: 'trg_video_index_delete_video_index2key',
        sql: `
          CREATE TRIGGER trg_video_index_delete_video_index2key
          AFTER DELETE ON video_index
          FOR EACH ROW
          BEGIN
            DELETE FROM video_index2key WHERE index_id = OLD.id;
          END;
        `,
      },
      {
        name: 'trg_video_index_delete_video_favorite',
        sql: `
          CREATE TRIGGER trg_video_index_delete_video_favorite
          AFTER DELETE ON video_index
          FOR EACH ROW
          BEGIN
            DELETE FROM video_favorite WHERE index_id = OLD.id;
          END;
        `,
      },
    ];

    for (const t of triggers) {
      const existing = await knex.raw("SELECT name FROM sqlite_master WHERE type='trigger' AND name=?", [t.name]);
      const triggerExists = Array.isArray(existing) ? existing.length > 0 : (existing?.rows || []).length > 0;
      if (triggerExists) continue;
      await knex.raw(t.sql);
      Logger.info(`✅ Created trigger ${t.name} on table ${this.tableName}`);
    }
  }
}

module.exports = new tableVideoIndex();
