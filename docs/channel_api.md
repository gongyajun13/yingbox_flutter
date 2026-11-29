# 通道契约

插件：`packages/yingbox_core`

| 通道 | 名称 | 方向 |
| --- | --- | --- |
| 方法通道 | `yingbox_core/player` | Dart → 原生 |
| 事件通道 | `yingbox_core/player_events` | 原生 → Dart |

所有事件都带 `playerId`，Dart 侧按 id 过滤，多实例互不干扰。

## 方法

### createPlayer

```dart
{'engine': 'exo' | 'ijk'} → {'playerId': int, 'textureId': int, 'engine': String}
```

- `playerId` 与 `textureId` 相同（一个播放器独占一个纹理）
- `engine` 缺省按 `exo` 处理；`ijk` 用于 WMV/ASF/RM/RMVB

### disposePlayer

```dart
{'playerId': int} → null
```

释放解码器、Surface 与纹理。重复调用安全。

### open

```dart
{'playerId': int, 'uri': String} → null
```

支持 `content://`、`file://`、`http(s)://`、本地绝对路径。
同一播放器连续 open 会先释放上一路媒体。

### play / pause

```dart
{'playerId': int} → null
```

### seekTo

```dart
{'playerId': int, 'positionMs': int} → null
```

### setSpeed

```dart
{'playerId': int, 'speed': double} → null
```

Exo 支持 0.25–8.0；ijk 上限 4.0，超出会被钳制。

### pickVideo

```dart
null → String?   // 取消返回 null
```

系统 SAF 文件选择器，返回可长期读取的 `content://`。

### listVideos

```dart
{'limit': int?} → List<Map>
// [{id, uri, title, durationMs, sizeBytes, width, height,
//   dateModifiedMs, mimeType, folder}]
```

MediaStore 查询，按 `DATE_MODIFIED DESC`，缺省最多 800 条（`limit` 可调）。

- `folder`：29+ 取 `RELATIVE_PATH` 最后一段，老版本取绝对路径的父目录名
- 需要 `READ_MEDIA_VIDEO`（33+）或 `READ_EXTERNAL_STORAGE`（≤32），未授权时通常返回空列表

### loadThumbnail

```dart
{'id': String, 'size': int?} → String?
```

生成/复用一张 `size`（缺省 480）见方的 JPEG 封面，落在应用 `cacheDir/yb_thumbs/`，返回绝对路径；失败返回 null。Dart 侧直接 `Image.file`。

### renameVideo

```dart
{'id': String, 'name': String} → {'name': String}
```

只改 `DISPLAY_NAME`（≤28 同时改 `DATA`），扩展名由原生按原文件补回，返回值是系统最终落盘的文件名。

- 28 及以下：需要 `WRITE_EXTERNAL_STORAGE`；缺权限时原生自己发起运行时请求，结果回来再继续执行，Dart 只等一次调用。
- 29：非本应用创建的文件抛 `RecoverableSecurityException`，原生用它的 `IntentSender` 弹系统确认，用户允许后重试。
- 30+：拿不到可恢复异常时，退回 `MediaStore.createWriteRequest` 的授权弹窗。
- 用户取消授权抛 `cancelled`；系统拒绝抛 `permission_denied`。

### deleteVideo

```dart
{'id': String} → {'fileLeft': bool, 'needSaf': bool, 'path': String?, 'indexGone': bool}
```

删 MediaStore 条目 + 物理文件。29+ 先标 `IS_PENDING` 再删，规避「只摘索引、文件残留」的 ROM 行为；Android 10 及以下如果索引删了文件还在，用 legacy 写权限 `File.delete()` 补刀。

- `path` 是物理路径；`indexGone` 表示索引是否已经移除。
- `needSaf = true`：没有覆盖该文件的目录授权，删不干净，Dart 侧弹「授权文件夹」入口；授权后把 `path` 交给 `deletePath` 收尾。
- 文件已被 SAF 删掉、只剩索引删不掉时，原生会触发一次 `MediaScannerConnection.scanFile` 让扫码把残留条目带走，按成功返回。

### pickManageFolder

```dart
null → {'uri', 'name', 'path'}?
```

打开系统文件夹选择器（`ACTION_OPEN_DOCUMENT_TREE`），`takePersistableUriPermission` 持久化读写授权；用户取消返回 `null`。Android 11+ 不允许选内部存储根和 Download 根，属系统限制。

### listManageFolders

```dart
null → [{'uri', 'name', 'path'}]
```

列出已持久化、带写权限的目录树。`path` 由 tree documentId 还原成绝对路径（`primary:` → `/storage/emulated/0`，其他卷 → `/storage/<volume>`）。

### removeManageFolder

```dart
{'uri': String} → true
```

释放某个目录的持久化授权。

### deletePath

```dart
{'path': String} → bool
```

按绝对路径，用已授权的目录树真删文件（`DocumentsContract.deleteDocument`），随后触发媒体扫描清理索引。用于「删除时文件残留」的补刀。

### checkMediaPermission

```dart
null → bool
```

是否已拿到读取媒体库的权限（33+ 判 `READ_MEDIA_VIDEO`，其余判 `READ_EXTERNAL_STORAGE`）。

### requestMediaPermission

```dart
null → bool
```

拉起系统权限弹窗，用户选择后回结果；再次请求被系统拒绝时直接回 false，需要引导去设置页。

## 事件

统一结构：`{playerId, type, ...}`

| type | 附加字段 | 触发时机 |
| --- | --- | --- |
| `state` | `state`: idle / buffering / ready / ended | 播放状态迁移 |
| `playing` | `playing`: bool | 播放/暂停切换 |
| `progress` | `positionMs`, `durationMs`（Exo 另带 `bufferedMs`） | 播放中每 250ms |
| `videoSize` | `width`, `height`, `rotation` | 首帧或分辨率变化；rotation ∈ 0/90/180/270 |
| `error` | `message` | 解码/IO 失败，message 为原生错误码描述 |

## Dart 侧封装（YbPlayer）

- **引擎路由**：`ybNeedsIjk(uri, displayName:)` 按真实文件名判后缀。`content://` 地址本身不带扩展名，媒体库播放必须传 `displayName`（即视频文件名），否则 RMVB 会误走 exo。
- **事件分发**：广播流全进程只订阅一次（`_ensureSource`），按 `playerId` 转发到各自的 `StreamController`；`dispose()` 先 `remove + close` 通道再调 `disposePlayer`，防止新旧实例串事件。
- **续播**：`progress_repository` 存 `positionMs/durationMs`；落位时机在首次 `progress` 事件带出真实 `durationMs` 之后（ready 时 duration 仍为 0），剩余不足 3s 视为看完从头播。

## 约定

- 事件可能早于 `open` 的 Future 返回，接收方不要依赖顺序
- `rotation` 由 Dart 侧消费（`RotatedBox`），原生不旋转画面
- 新增字段保持向后兼容；删改字段必须同步更新本文件与 `yb_player.dart`
- 原生错误只回码值和英文描述，中文文案在 Dart 侧映射
