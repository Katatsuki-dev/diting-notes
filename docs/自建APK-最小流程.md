# 不装 Android Studio，在手机上从零编一个 APK

产物参考：`com.yg.camshot`，**12.7 KB**，Camera2，点一次拍一张 1920×1080 JPEG。

## 工具链
| 环节 | 工具 |
|---|---|
| 编译 Java | `javac --release 8` |
| Android 类库 | `android.jar`（platforms/android-34） |
| 转 dex | **r8 里的 D8**：`java -cp r8.jar com.android.tools.r8.D8 --min-api 29 --output out *.class` |
| 打包 | `aapt2 link -o base.apk -I android.jar --manifest AndroidManifest.xml` |
| 对齐 | `zipalign -f 4 base.apk aligned.apk` |
| 签名 | `keytool -genkeypair …` + `apksigner sign --ks …` |

## 顺序
```
javac → D8 → aapt2 link → zip 塞 classes.dex → zipalign → apksigner
```

## 六个坑
1. **不要用 `-bootclasspath android.jar`**：会把 JDK 的 `java.io` 顶掉，报"package java.io does not exist"。用 `-cp` + `--release 8`。
2. **D8 用 r8.jar 里那个**：某些随包 `d8.jar` 在 JDK 21 上 NPE（`String.length() because null`）。
3. **`aapt2 link` 只要清单就能出 APK**，无资源不用先 `compile`。
4. **dex 手动塞**：`cd out && zip -q base.apk classes.dex`，再对齐、再签名。
5. **装不上先换命令**：`adb install` → `INSTALL_FAILED_USER_RESTRICTED`；改用 `adb shell pm install -r -g -t /data/local/tmp/x.apk`。
6. **写不了 `/sdcard/DCIM`**：targetSdk 34 分区存储禁止；用 `getExternalFilesDir(null)`。

## 相机 API 选择
- Camera1（`android.hardware.Camera`）在新机器上拿不到（只有 HAL3）
- 必须 Camera2：`openCamera` → `ImageReader(JPEG)` → `createCaptureSession` → `TEMPLATE_STILL_CAPTURE`
