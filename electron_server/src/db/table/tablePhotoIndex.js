const knexUtil = require('../knexUtil');
const dbUtil = require('../dbUtil');
const Logger = require('../../utils/logger');

class tablePhotoIndex {
  constructor() {
    this.tableName = 'photo_index';
  }

  async ensureColumns(knex) {
    const info = await knex.raw(`PRAGMA table_info('${this.tableName}')`).catch(() => null);
    const rows = Array.isArray(info) ? info : ((info?.rows || info) ?? []);
    const colNames = new Set((rows || []).map(r => (r && r.name ? String(r.name) : '')).filter(Boolean));

    const addColumn = async (name, sqlType) => {
      try {
        await knex.raw(`ALTER TABLE ${this.tableName} ADD COLUMN ${name} ${sqlType}`);
      } catch (_) {}
    };

    if (!colNames.has('gen_hash')) {
      await addColumn('gen_hash', 'INTEGER DEFAULT 0');
    }
    if (!colNames.has('gen_phash')) {
      await addColumn('gen_phash', 'INTEGER DEFAULT 0');
    }
    if (!colNames.has('gen_gps_add')) {
      await addColumn('gen_gps_add', 'INTEGER DEFAULT 0');
    }
    if (!colNames.has('lvp_id')) {
      await addColumn('lvp_id', 'TEXT');
    }
  }

  /**
   * 创建 photo_index 表
   * @param {Object} connection 数据库连接对象
   */
  async createTable(connection = null) {
    let knex;
    if (connection) {
      knex = connection.knex;
    } else {
      knex = knexUtil.getInstance(dbUtil.DB_PATHS.PHOTO_DB);
    }

    // 检查表是否已存在
    const tableExists = await knex.schema.hasTable(this.tableName);
    if (!tableExists) {
      await knex.schema.createTable(this.tableName, table => {
        table.increments('id').primary();
        table.string('path').notNullable(); // 路径
        table.string('filename').notNullable(); // 文件名
        table.string('file_hash'); // 文件哈希
        table.boolean('is_file').defaultTo(1); // 是否为文件
        table.boolean('in_trash').defaultTo(0); // 是否在回收站
        table.datetime('in_trash_time'); // 回收站时间
        table.datetime('ctime'); // 创建时间
        table.datetime('mtime'); // 修改时间
        table.datetime('original_time').defaultTo(0); // 注意：datetime类型存0可能在某些数据库有差异，但在sqlite通常没问题作为兼容
        table.date('original_date'); // 拍摄日期
        table.integer('is_lvp').defaultTo(0); // 是否为livephoto
        table.integer('is_merge_lvp').defaultTo(0); // 是否为合并后的livephoto 照片和视频都在一个文件里,通过exif判断
        table.string('live_filename'); // 配套livephoto的视频文件名
        table.string('lvp_id'); // Live Photo 内容标识符（com.apple.quicktime.content.identifier）
        table.integer('size').defaultTo(0); // 文件大小
        table.integer('type').defaultTo(0); // 文件类型
        table.integer('width').defaultTo(0); // 宽度
        table.integer('height').defaultTo(0); // 高度
        table.integer('duration').defaultTo(0); // 持续时间
        table.float('latitude').defaultTo(0); // 纬度
        table.float('longitude').defaultTo(0); // 经度
        table.string('phash'); // phash
        table.string('geohash'); // 地理位置哈希
        table.string('geohash2'); // 地理位置哈希
        table.string('geohash3'); // 地理位置哈希
        table.string('geohash4'); // 地理位置哈希
        table.string('geohash5'); // 地理位置哈希
        table.string('geohash6'); // 地理位置哈希
        table.string('ext').defaultTo(''); // 扩展名
        table.string('raw_filename'); // 配套raw文件名
        table.string('camera'); // 拍摄设备型号
        table.timestamp('create_time').defaultTo(knex.fn.now()); // 创建时间
        table.integer('check_time').defaultTo(0); // 检查时间
        table.string('is_show').defaultTo('1'); // 用户指定 TEXT DEFAULT (1)
        table.integer('gen_tags').defaultTo(0); // 是否已经生成标签
        table.integer('gen_phash').defaultTo(0); // 是否已经生成phash
        table.integer('gen_describe').defaultTo(0); // 是否已经生成描述
        table.integer('gen_place').defaultTo(0); // 是否已经生成场景信息
        table.integer('gen_ocr').defaultTo(0); // 是否已经生成ocr
        table.integer('gen_faces').defaultTo(0); // 是否已经生成人脸
        table.integer('gen_tiny').defaultTo(0); // 是否已经生成缩略图
        table.integer('gen_hash').defaultTo(0); // 是否已完成去重检测：0未开始 1待检测 2已检测
        table.integer('gen_gps_add').defaultTo(0); // GPS补充扫描状态：0待扫描 1已扫描/已补充 2已跳过
      });
      Logger.info(`✅ Table ${this.tableName} created`);
    } else {
      await this.ensureColumns(knex);
    }
  }

  /**
   * 创建索引
   * @param {Object} connection 数据库连接对象
   */
  async createIndexes(connection = null) {
    let knex;
    if (connection) {
      knex = connection.knex;
    } else {
      knex = knexUtil.getInstance(dbUtil.DB_PATHS.PHOTO_DB);
    }

    // 检查索引是否已存在
    const existingIndexes = await knex.raw(`SELECT name FROM sqlite_master WHERE type='index' AND tbl_name='${this.tableName}'`);
    const indexNames = Array.isArray(existingIndexes) ? existingIndexes.map(row => row.name) : (existingIndexes?.rows || []).map(row => row.name);

    const targetIndexes = [
      {
        columns: ['path', 'filename', 'is_file', 'in_trash', 'type', 'original_time'],
        name: 'idx_photo_index_path_filename_time',
        unique: true,
      },
      {
        columns: ['path', 'filename', 'is_file', 'in_trash', 'type', 'original_date'],
        name: 'idx_photo_index_path_filename_date',
        unique: true,
      },
      {
        columns: ['path', 'filename', 'is_file', 'in_trash', 'type', 'geohash'],
        name: 'idx_photo_index_path_filename_geohash',
        unique: true,
      },
      {
        columns: ['path', 'filename', 'is_file', 'in_trash', 'type', 'camera'],
        name: 'idx_photo_index_path_filename_camera',
        unique: true,
      },
      {
        columns: ['path', 'live_filename'],
        name: 'idx_photo_index_path_live_filename',
        unique: false,
      },
      {
        columns: ['path', 'lvp_id'],
        name: 'idx_photo_index_path_lvp_id',
        unique: false,
      },
      {
        columns: ['path', 'raw_filename'],
        name: 'idx_photo_index_path_raw_filename',
        unique: false,
      },
      { columns: ['file_hash'], name: 'idx_photo_index_file_hash', unique: false },
      { columns: ['geohash2'], name: 'idx_photo_index_geohash2', unique: false },
      { columns: ['geohash3'], name: 'idx_photo_index_geohash3', unique: false },
      { columns: ['geohash4'], name: 'idx_photo_index_geohash4', unique: false },
      { columns: ['geohash5'], name: 'idx_photo_index_geohash5', unique: false },
      { columns: ['geohash6'], name: 'idx_photo_index_geohash6', unique: false },
      { columns: ['original_time'], name: 'idx_photo_index_original_time', unique: false },

      { columns: ['gen_faces', 'is_file', 'in_trash', 'type', 'original_time', 'id'], name: 'idx_photo_index_gen_faces_queue', unique: false },
      { columns: ['gen_place', 'is_file', 'in_trash', 'type', 'id'], name: 'idx_photo_index_gen_place_queue', unique: false },

      { columns: ['gen_phash', 'id'], name: 'idx_photo_index_gen_phash_queue', unique: false },
      { columns: ['gen_phash', 'phash', 'id'], name: 'idx_photo_index_gen_phash_phash', unique: false },
      { columns: ['gen_gps_add', 'camera', 'original_time', 'id'], name: 'idx_photo_index_gen_gps_add_queue', unique: false },
    ];

    let createdAny = false;
    const createdIndexNames = [];
    for (const index of targetIndexes) {
      if (!indexNames.includes(index.name)) {
        await knex.schema.alterTable(this.tableName, table => {
          if (index.unique) {
            table.unique(index.columns, index.name);
          } else {
            table.index(index.columns, index.name);
          }
        });
        createdAny = true;
        createdIndexNames.push(index.name);
        Logger.info(`✅ Created index ${index.name} on table ${this.tableName}`);
      }
    }

    // 业务读查询几乎都带 is_file = 1 AND in_trash = 0，用部分索引只收录可见照片，
    // 索引更小且能避免过滤时回表；时间轴日期/年份分组用 (path, original_date, original_time) 覆盖。
    const partialIndexes = [
      {
        name: 'idx_photo_tl_date',
        sql: `CREATE INDEX IF NOT EXISTS idx_photo_tl_date ON ${this.tableName}(path, original_date, original_time) WHERE is_file = 1 AND in_trash = 0`,
      },
      {
        name: 'idx_photo_browse_time',
        sql: `CREATE INDEX IF NOT EXISTS idx_photo_browse_time ON ${this.tableName}(original_time) WHERE is_file = 1 AND in_trash = 0`,
      },
      {
        name: 'idx_photo_trash_time',
        sql: `CREATE INDEX IF NOT EXISTS idx_photo_trash_time ON ${this.tableName}(in_trash_time) WHERE in_trash = 1`,
      },
      {
        name: 'idx_photo_hash_join',
        sql: `CREATE INDEX IF NOT EXISTS idx_photo_hash_join ON ${this.tableName}(file_hash, is_file, in_trash, type)`,
      },
    ];

    for (const index of partialIndexes) {
      if (indexNames.includes(index.name)) continue;
      await knex.raw(index.sql);
      createdAny = true;
      createdIndexNames.push(index.name);
      Logger.info(`✅ Created index ${index.name} on table ${this.tableName}`);
    }

    // 旧索引已被 idx_photo_tl_date 完全覆盖（前缀相同且多了 original_time），保留只会增加写入成本。
    if (indexNames.includes('idx_photo_index_path_original_date')) {
      await knex.raw('DROP INDEX IF EXISTS idx_photo_index_path_original_date').catch(() => {});
      createdAny = true;
      Logger.info(`🧹 Dropped redundant index idx_photo_index_path_original_date on table ${this.tableName}`);
    }

    // 只分析本次新建的索引，避免每次启动对大表全量 ANALYZE 拖慢启动。
    for (const indexName of createdIndexNames) {
      await knex.raw(`ANALYZE ${indexName}`).catch(() => {});
    }
    if (createdAny && createdIndexNames.length === 0) {
      await knex.raw(`ANALYZE ${this.tableName}`).catch(() => {});
    }

    await this.createTriggers({ knex });
  }

  async createTriggers(connection = null) {
    const knex = connection && connection.knex ? connection.knex : knexUtil.getInstance(dbUtil.DB_PATHS.PHOTO_DB);

    const hasSimilarTable = await knex.schema.hasTable('photo_similar').catch(() => false);
    if (!hasSimilarTable) return;

    const triggers = [
      {
        name: 'trg_photo_index_delete_photo_similar',
        sql: `
          CREATE TRIGGER trg_photo_index_delete_photo_similar
          AFTER DELETE ON photo_index
          FOR EACH ROW
          BEGIN
            DELETE FROM photo_similar WHERE index_id = OLD.id;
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

// 创建单例实例
const tablePhotoIndexInstance = new tablePhotoIndex();

// 导出单例实例
module.exports = tablePhotoIndexInstance;
