# 绿联 NAS 阅读 · KOReader 插件

在 Kindle 的 KOReader 中连接绿联 NAS 的「阅读」书库，打开 PDF 和 EPUB，并与绿联手机端、网页端同步阅读进度。

## 功能

- 浏览 NAS 书库、查看最近阅读、搜索书籍。
- 首次打开时下载原文件。下载后可从「离线缓存」继续阅读。
- 支持通过 UGREENlink 或局域网 HTTPS 登录，并支持 UGOS 两步验证。
- 使用同一个 UGOS 账号双向同步阅读进度。离线时保存待同步进度，恢复联网后尝试补传。

## 编译与打包

插件由 KOReader 直接加载 Lua 源码，无需编译。可直接安装源码中的 `ugnasreader.koplugin` 目录。需要 ZIP 安装包时，在项目根目录用 Python 3 运行以下命令。

```sh
python3 -m zipfile -c ugnasreader.koplugin.zip ugnasreader.koplugin/ LICENSE
```

## 安装

1. 在 Kindle 上安装 KOReader，并确认 NAS 上已安装 UGOS 的「阅读」应用，所用账号能打开书库。 [KOReader 安装说明](https://github.com/koreader/koreader/wiki/Installation-on-Kindle-devices)
2. 下载并解压发布包，也可以直接使用源码里的插件目录。 [下载最新版本](https://github.com/liuchao0807/ugnas-koreader/releases/latest)
3. 通过 USB 将整个 `ugnasreader.koplugin` 目录复制到 Kindle 根目录下的 `koreader/plugins/`。安装后的主文件路径为 `koreader/plugins/ugnasreader.koplugin/main.lua`。
4. 退出并重新启动 KOReader，在「工具」菜单打开「绿联 NAS 阅读」。

## 使用

### 登录 NAS

1. 连接 Kindle 的 Wi-Fi。公网访问时选「登录 NAS」，填写 NAS 的专属 UGREENlink 地址或 ID。局域网访问时选「局域网登录」，填写 NAS 的 HTTPS 地址。使用自签名证书时，还需填写证书的 SHA-256 指纹。
2. 输入登录 UGOS 网页时使用的 NAS 用户名和密码，点「登录并保存密码」。如果启用了两步验证，按提示输入动态验证码，也可以通过账号已绑定的应急邮箱收取验证码。
3. 会话过期时，插件会尝试用已保存的密码重新登录。如果 UGOS 要求再次验证，可打开「登录 NAS」，点「使用已保存的密码」并完成验证。

密码以明文保存在 Kindle 的 `koreader/settings/ugnas-reader.json`，请妥善保管该文件。

### 打开书籍与同步进度

- 从「NAS 书库」「最近阅读」或「搜索书籍」选一本书，插件会下载并打开它。断网后，可从「离线缓存」打开已下载的书。
- 阅读时保持 Wi-Fi 可用，插件会自动同步。要立即同步当前书籍，在阅读界面的「工具」菜单选择「绿联阅读：现在同步」。在「绿联 NAS 阅读 → 同步状态」查看同步结果和待同步书籍数。
- PDF 按物理页码同步。EPUB 通过正文定位，排版和屏幕尺寸可能影响跳转位置。纯图片页或无法匹配正文时，插件保留本地阅读位置。
