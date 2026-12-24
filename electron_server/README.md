安装说明
目前better-sqlite3最高支持的版本是electron37
https://github.com/WiseLibs/better-sqlite3/releases?page=1

    安装better-sqlite3需要从用electron-rebuid来重新编译适应当前的electron版本
        node_modules/.bin/electron-rebuild -f -w better-sqlite3

    ELECTRON和nodejs版本对应关系 最好使用对应的nodejs开发版本
        https://www.electronjs.org/zh/docs/latest/tutorial/electron-timelines

引用的lib说明
portfinder: 用于查找可用端口
knex: 用于操作数据库
sharp: 用于图片处理

无头模式（headless / 服务端模式）
不启动 Electron 桌面外壳，只运行后端服务（与原 Docker 镜像的运行方式一致，同样适用于裸机部署）：

    npm run start:headless        # 等价于 node src/main_nascab_os.js

    说明：
    - 仅支持纯 Node.js 运行，无头模式下 NODE_ENV 默认取 production，可用环境变量显式覆盖

    原生模块编译（重要）：
    - 根 package.json 的 postinstall 是 npx @electron/rebuild，npm i 会把原生模块按 Electron ABI 重编；
      无头模式用纯 Node 运行，必须按当前 Node ABI 重新编译，否则加载时会报模块不匹配
    - 推荐流程（在 electron_server 目录下）：
        npm ci --ignore-scripts     # 安装依赖，跳过所有安装脚本（避免按 Electron ABI 重编）
        npm rebuild                 # 按当前 Node 重新执行原生模块安装脚本（优先下载预编译产物，否则源码编译）
    - 涉及的原生模块：better-sqlite3、bcrypt、node-pty、nodejieba、sharp、onnxruntime-node、node-datachannel
    - 推荐 Node 22；可用 node -p process.versions.modules 查看 ABI，更换 Node 大版本后需重新 npm rebuild
    - 源码编译需要工具链：macOS 执行 xcode-select --install，Debian/Ubuntu 安装 build-essential 与 python3
    - 强制单模块源码编译：npm rebuild better-sqlite3 --build-from-source
    - nodejieba 使用自带 node-pre-gyp，预编译产物与系统不匹配（如 glibc 偏低）时：
        cd node_modules/nodejieba && npx @mapbox/node-pre-gyp install --fallback-to-build
    - 验证（会真正加载原生绑定；只 require() 可能在 ABI 不匹配时仍然通过，better-sqlite3 是延迟加载绑定的）：
        node -e "new (require('better-sqlite3'))(':memory:').close();require('bcrypt');require('node-pty');require('nodejieba');require('sharp');require('onnxruntime-node');require('node-datachannel');console.log('native modules ok')"
    - npm run rebuild / npm run rebuild-sqlite 是给 Electron 用的，无头模式不要执行；
      桌面与无头产物会互相覆盖，切换运行模式后需重新编译

    数据目录（数据库、缓存等）：
    - 环境变量 NASCAB_DATA_DIR（兼容旧变量 userDataFolder，两者都设置时 NASCAB_DATA_DIR 优先）
    - 未设置时的平台默认目录：
        Linux:   $XDG_DATA_HOME/nascab 或 ~/.local/share/nascab
        macOS:   ~/Library/Application Support/NasCabOS
        Windows: %APPDATA%/NasCabOS
    - 若同目录下存在旧版默认的 <cwd>/data（含 database 子目录），会继续沿用并打印告警，避免升级后数据"消失"
    - 数据目录若位于程序/代码目录内，启动时会打印告警，建议用 NASCAB_DATA_DIR 指向独立目录

    日志目录：
    - 环境变量 NASCAB_LOG_DIR
    - 未设置时为 <数据目录>/logs

    管理员凭据：
    - 无头模式下会把当前 super_admin 的用户名与密码明文写入 <数据目录>/nascabos_admin_account（权限 0600，已存在时会覆盖）

