# Vision Pro Immersive Media Player（VPIMP）— Apple Vision Pro AI 即時 2D 轉 3D 空間影音播放器

**VPIMP（Vision Pro Immersive Media Player）** 是一款專為 **Apple Vision Pro（visionOS 2.0+）** 打造的次世代空間媒體播放器。內建 **libmpv + FFmpeg** 全格式解碼核心、**Apple Neural Engine 即時 AI 單目深度估計**與 **Metal GPU 逐像素雙眼立體著色器（Stereo DIBR）**，無須預先轉檔即可將任何一般 2D 影片（包含 1080p / 4K 藍光 MKV、Dolby TrueHD 7.1 Atmos、DTS）即時轉換為具真實雙眼視差的立體 3D 巨幕，並完整相容 visionOS 原生系統環境（如月球、胡德山）與右上角 Digital Crown 旋鈕沉浸度調整。

---

## 目錄

- [核心功能](#核心功能)
- [系統架構](#系統架構)
- [目錄結構](#目錄結構)
- [核心演算法詳解](#核心演算法詳解)
  - [1. AI 單目深度估計（Depth Anything V2）](#1-ai-單目深度估計depth-anything-v2)
  - [2. 穩健正規化與切鏡偵測（Scene-Cut Snap）](#2-穩健正規化與切鏡偵測scene-cut-snap)
  - [3. Metal GPU 逐像素雙眼立體合成與色彩管理（Stereo DIBR + SDR/HDR）](#3-metal-gpu-逐像素雙眼立體合成與色彩管理stereo-dibr--sdrhdr)
  - [4. RealityKit 左右眼獨立渲染（CameraIndexSwitch）](#4-realitykit-左右眼獨立渲染cameraindexswitch)
  - [5. 同資料夾模糊檔名字幕自動比對、多編碼轉 UTF-8 與 CJK 字型備援](#5-同資料夾模糊檔名字幕自動比對多編碼轉-utf-8-與-cjk-字型備援)
  - [6. 區網 SMB 高速串流代理與極速跳轉流程（LocalSmbStreamProxy）](#6-區網-smb-高速串流代理與極速跳轉流程localsmbstreamproxy)
- [環境需求與建置方式](#環境需求與建置方式)
- [使用指南](#使用指南)
- [常見問題與排錯](#常見問題與排錯)

---

## 核心功能

- **全格式原生 4K 藍光解碼引擎（MPVKit）**：整合 `libmpv 0.42.0` + `FFmpeg` + `libass` + `dav1d` + `libdovi` + `VideoToolbox` 硬體解碼，原生播放 `.mkv / .mp4 / .mov / .ts / .m2ts / .webm / .avi / .wmv / .asf`，支援 **原生 4K UHD（`3840×2160`）1:1 渲染**（控制面板可即時免重開切換 **`4K 原畫` / `2K` / `1080p`** 畫質上限，4K 模式自動切換為 3 組 IOSurface 環形緩衝控管記憶體）、**Dolby TrueHD 7.1 Atmos、DTS-HD MA、AC-3、EAC-3、FLAC、AAC** 多音軌切換與 **ASS / SRT / 藍光 HDMV PGS** 字幕，並內建 **WMV / ASF 專屬軟體流暢解碼配置**（`hwdec=no`、`vd-lavc-skiploopfilter=all`、`framedrop=decoder+vo`、時間戳修正）。
- **極速快轉跳轉優化**：時間軸滑桿採「拖曳預覽、放手單次跳轉」機制搭配 `libmpv` **關鍵影格瞬跳（`hr-seek=no` + `absolute+keyframes`）** 與 SMB 代理的檔案大小快取及 **128 KB 首塊快速首發**，大幅縮短快轉 10 分鐘以上的等待停頓。
- **AI 即時 2D → 3D 雙眼立體轉換**：透過 Apple 官方 FP16 Core ML 模型 `DepthAnythingV2SmallF16` 在 Neural Engine 即時運算，搭配 Metal GPU 逐像素合成左右眼畫面，免預先轉檔、開片即享 3D 效果，並可隨時一鍵切換 2D 原畫質／3D 立體模式與即時調整景深強度、焦點平面（出屏／入屏）及防閃爍平滑度。
- **平面巨幕與弧形巨幕雙模式＋原生環境常駐**：兩種模式皆內建 visionOS 原生環境（月球、胡德山、優勝美地等），觀影時可直接轉動右上角 **Digital Crown 旋鈕** 自由調整沉浸度（0%–100%）。
- **透明自適應播放視窗**：播放視窗採用全透明背景，開片或切換不同長寬比影片（16:9 / 2.39:1 寬銀幕 / 4:3 / 直式影片）時自動鎖定等比例視窗尺寸，四周預留安全操作邊距，可用手拖移至任意空間位置（含躺看天花板）並從四角等比例縮放。
- **區域網路串流與自動搜尋（內建修補高速版 SMB2/3 + WebDAV）**：
  - 結合 **Bonjour（mDNS）** 與區網 `/24` 並行連接埠掃描，自動探索家中 NAS 與電腦。
  - 內建修補版靜態函式庫 `Packages/SMBClient`：啟用 **`SMB2_GLOBAL_CAP_LARGE_MTU`（單次讀取由 64 KB 提升至 1 MB）**、連往 NAS 之 **`TCP_NODELAY`**、**1 MB 接收緩衝**、**6 秒逾時自動重連**與 `Connection`/`ByteReader` 封包邊界防護；搭配本機 `127.0.0.1` HTTP/1.1 206 **長駐檔案句柄＋首尾元資料快取＋雙管線預讀代理**，高碼率 4K HDR10 藍光 Remux 亦能穩定流暢串流。
  - 自動記憶上次瀏覽的 NAS 伺服器與資料夾位置。
- **即時除錯資訊列（效能與串流監控）**：播放控制介面內建獨立 1 Hz 即時除錯列（可一鍵顯示／隱藏），即時顯示 **網路吞吐量（MB/s）、緩衝秒數、引擎狀態（播放中／緩衝中）、CPU%、GPU 顯存與實際渲染 FPS、記憶體用量（MB）及解析度／色彩空間（SDR／HDR10·2020／HLG）**，方便隨時掌握播放與串流健康度。
- **全格式影片靜態預覽縮圖與背景快取**：
  - 網路串流資料夾與觀看紀錄卡片皆顯示 **16:9 圓角靜態預覽圖**，採用 **RAM（`NSCache`）＋ App 本機磁碟（`Library/Caches/vpimp_thumbnails/`）** 雙層持久化快取，重開 App 後仍可秒開顯示。
  - 採用 **2 條復用 SMB 連線池 ＋ 首輪 512 KB 快速讀取 ＋ FFmpeg 並行快速解碼**，並在**播放影片時同步於背景低優先度預載同資料夾其餘影片縮圖**，看完影片回到清單即已全部出圖。
- **我的最愛（磁碟／資料夾星號收藏）**：瀏覽網路串流時可將任何共享磁碟或深層資料夾打星號加入「我的最愛」，一鍵直達。
- **智慧字幕載入、多編碼自動轉 UTF-8 與內建 CJK 字型防方框**：自動掃描同資料夾（本機／SMB／WebDAV）與影片檔名重疊的字幕檔並優先載入繁中／雙語字幕；自動將 **Big5／GB18030／GBK／UTF-16／Shift-JIS／EUC-KR** 字幕轉碼為標準 UTF-8，並直接內建開源 **`Noto Sans CJK TC`** 字型（透過 `CTFontManagerRegisterFontsForURL` 行程內註冊讓 `libass` CoreText 首次查詢即命中），徹底根治中文字幕變方框（`□□□`）與字幕出現時的影片延遲掉幀。
- **GPU 色彩管理（SDR / HDR10 PQ / HLG / BT.2020）**：在 Metal GPU 計算著色器內即時完成 sRGB→Linear 轉換、HDR10（SMPTE ST 2084 PQ）與 HLG 柔和色調映射及 BT.2020 廣色域矩陣轉換，消除 RealityKit 畫面偏白蒼白現象，同時維持 32-bit `rgba8Unorm` 高頻寬效率。
- **完整觀看紀錄與獨立設定記憶**：自動記憶每部本機與 NAS 影片的播放進度、倍速、音軌、**完整字幕選擇（含內封軌、自動載入外掛檔名、手動外掛路徑與明確關閉狀態）**、銀幕造型與所有 AI 3D 參數。

---

## 系統架構

```mermaid
flowchart TD
    subgraph Sources["媒體來源層"]
        Local["本機檔案 (Security-Scoped Bookmark)"]
        SMB["區網 SMB2/3 NAS (SMBClient)"]
        WebDAV["WebDAV HTTP/HTTPS"]
        LAN["區網自動探索 (Bonjour + /24 掃描)"]
    end

    subgraph Proxy["串流與字幕前置層"]
        HTTPProxy["LocalSmbStreamProxy (TCP_NODELAY)<br/>127.0.0.1 HTTP 206 · 長駐 SMB 句柄 · 128KB 首發→1MB 雙管線"]
        SubLoader["SubtitleAutoLoader<br/>同資料夾模糊檔名比對 + Big5/GB18030/UTF-16→UTF-8"]
    end

    subgraph Core["播放與解碼核心"]
        MPV["MpvPlaybackEngine (MPVKit / libmpv)<br/>VideoToolbox 硬解 · 原生 4K UHD (3840×2160) / 2K / 1080p 即時切換<br/>Noto Sans CJK TC 原生 libass 字幕 · 自適應 3/5 組 IOSurface 環形緩衝"]
    end

    subgraph AI["AI 深度與立體合成管線"]
        ANE["AIDepthEstimator (Apple Neural Engine)<br/>DepthAnythingV2SmallF16 (518×392 FP16)<br/>12 Hz 非同步推論 + 5%-95% 分位數 + 切鏡偵測"]
        Metal["StereoDIBRSynthesizer (Metal GPU Compute)<br/>Kernel 1: 5點平滑 + S曲線 + GPU EMA<br/>Kernel 2: 3次連續不動點視差合成 + SDR/PQ/HLG/BT.2020 色彩管理"]
    end

    subgraph Render["visionOS 空間呈現層 (WindowGroup)"]
        Shader["StereoCinemaMaterial.reality<br/>CameraIndexSwitch (左眼 / 右眼獨立材質)"]
        Screen["StereoScreenWindowView (RealityView)<br/>平面巨幕 / 弧形巨幕 · 全透明等比鎖定視窗<br/>原生系統環境 (月球 + Digital Crown 旋鈕)"]
    end

    SMB --> HTTPProxy --> MPV
    WebDAV --> MPV
    Local --> MPV
    LAN -.-> SMB
    LAN -.-> WebDAV
    Local --> SubLoader --> MPV
    SMB --> SubLoader
    WebDAV --> SubLoader

    MPV -->|"IOSurface CVPixelBuffer"| Metal
    MPV -->|"12 Hz 影格取樣"| ANE
    ANE -->|"518×392 DepthMapFrame"| Metal
    Metal -->|"Left / Right LowLevelTexture (32-bit rgba8Unorm)"| Shader --> Screen
```

---

## 目錄結構

```text
VPIMP/
├── project.yml                              # XcodeGen 專案定義檔（MPVKit、原生 SMBClient 靜態函式庫、Info.plist）
├── IINA-Vision.xcodeproj/                   # Xcode 專案檔（含關閉 Metal API Validation 之 Scheme）
├── Packages/
│   └── SMBClient/                           # 內建修補版 SMB2/3 函式庫（強化 Connection / ByteReader 封包邊界防護）
├── Scripts/
│   └── download_depth_model.sh              # 自動從 Hugging Face 下載 Core ML DepthAnythingV2SmallF16
└── IINAVision/
    ├── IINAVisionApp.swift                  # App 進入點：主控視窗與全透明 3D 播放視窗 Scene 定義
    ├── Info.plist                           # 區域網路、Bonjour (_smb/_webdav/_webdavs) 與 ATS 權限
    ├── AI/
    │   └── AIDepthEstimator.swift           # Core ML Neural Engine 深度估計、分位數統計與切鏡偵測
    ├── Models/
    │   ├── SpatialViewingMode.swift         # 銀幕模式（平面／弧形）與 AI 3D 參數資料模型
    │   └── WatchHistoryStore.swift          # 觀看紀錄與單片獨立設定持久化（UserDefaults）
    ├── Network/
    │   ├── NetworkModels.swift              # 伺服器、檔案過濾、上次位置記憶與最愛資料夾模型
    │   ├── LanServerDiscovery.swift         # Bonjour (NWBrowser) + 區域網 /24 TCP 並行掃描器
    │   ├── SmbService.swift                 # SMB2/3 共享列舉、瀏覽與字幕檔下載（SMBClient）
    │   ├── LocalSmbStreamProxy.swift        # 本機 127.0.0.1 HTTP 206 1MB 雙管線預讀串流代理
    │   └── WebDavService.swift              # WebDAV PROPFIND XML 解析與 Basic Auth 下載
    ├── Player/
    │   ├── MpvPlaybackEngine.swift          # libmpv 播放核心、MKV 快速開片、關鍵影格瞬跳、WMV 調校、渲染防掉喚醒與字型註冊
    │   ├── Native4KHardwareEngine.swift     # 實驗性 FFmpeg + VideoToolbox 原生 4K 硬解管線
    │   ├── PerformanceMonitor.swift         # 1 Hz 即時除錯監控（SMB 網路流量、緩衝秒數、CPU%、GPU 顯存/FPS、記憶體）
    │   ├── SpatialPlayerViewModel.swift     # 全域狀態管理（@Observable）、自動字幕、字幕紀錄還原與歷史同步
    │   ├── SubtitleAutoLoader.swift         # 同資料夾模糊檔名比對、Big5/GB18030/UTF-16→UTF-8 轉碼快取
    │   └── VideoThumbnailCache.swift        # 2 連線復用 SMB 池、512KB 首讀、FFmpeg 縮圖擷取、磁碟快取與背景預載
    ├── Spatial/
    │   ├── StereoDIBRSynthesizer.swift      # Metal GPU 雙核計算著色器（深度平滑 + 左右眼 DIBR + SDR/HDR 色彩管理）
    │   └── SpatialCinemaMeshBuilder.swift   # 空間銀幕幾何建立器
    ├── Views/
    │   ├── ContentView.swift                # 左側導覽列（播放器／網路串流／我的最愛／觀看紀錄）與自適應主控面板
    │   ├── StereoScreenWindowView.swift     # 全透明等比例 3D 播放視窗與弧形／平面巨幕切換
    │   ├── NetworkBrowserView.swift         # 區網自動探索、伺服器管理、資料夾瀏覽與星號收藏
    │   ├── FavoritesView.swift              # 「我的最愛」磁碟／資料夾快速入口
    │   ├── WatchHistoryView.swift           # 「觀看紀錄」卡片清單與一鍵續播
    │   └── ImmersiveCinemaView.swift        # 編譯材質載入工具與獨立沉浸空間支援
    └── Resources/
        ├── StereoCinemaMaterial.usda        # MaterialX / USD 雙眼立體著色器原始定義
        ├── StereoCinemaMaterial.reality     # 經 realitytool 針對 xros 2.0 預編譯之二進位材質
        ├── Fonts/
        │   └── NotoSansTC-Medium.otf        # 內建繁簡中文 Noto Sans CJK TC 字型（供 libass 零延遲直接載入）
        └── Models/
            └── DepthAnythingV2SmallF16.mlpackage  # （由腳本下載，不進 Git）Core ML AI 深度模型
```

---

## 核心演算法詳解

### 1. AI 單目深度估計（Depth Anything V2）
- 檔案：`IINAVision/AI/AIDepthEstimator.swift`
- 採用 Apple 官方轉換的 Core ML 模型 **`DepthAnythingV2SmallF16`**（底層為 **DINOv2 ViT-Small + DPT Decoder**，FP16 量化，輸出解析度 **`518 × 392`** 單通道 Float16 逆深度圖）。
- **硬體隔離策略**：將 `MLModelConfiguration.computeUnits` 明確設為 **`.cpuAndNeuralEngine`**，讓 AI 推論完全專跑於 Vision Pro 的 **Apple Neural Engine（ANE）**，絕不與 RealityKit 90Hz 雙眼 GPU 渲染搶資源。
- 採 **12 Hz 非同步抽幀**（每 83 ms 推論一次，單次推論期間自動略過重疊請求避免堆積），完整保留原始 `518 × 392`（超過 20 萬像素）深度圖直通 Metal GPU，不經 CPU 降採樣。

### 2. 穩健正規化與切鏡偵測（Scene-Cut Snap）
- 檔案：`IINAVision/AI/AIDepthEstimator.swift`
- **5%–95% 稀疏分位數統計**：每張深度圖僅在 CPU 上對 `16 × 12`（192 個點，耗時 < 0.02 ms）取樣排序，取得 `p05` 與 `p95` 作為有效深度區間，徹底避免單一極端雜訊像素將整張深度圖壓扁。
- **切鏡偵測（Scene-Cut Detection）**：比對前後兩幀正規化特徵簽名的平均絕對誤差（MAD）；當誤差 `> 0.16` 時判定為鏡頭切換，通知 GPU 著色器將時間平滑係數瞬間拉高至 `alpha = 1.0`，消除切鏡時的舊畫面 3D 殘影延遲。

### 3. Metal GPU 逐像素雙眼立體合成與色彩管理（Stereo DIBR + SDR/HDR）
- 檔案：`IINAVision/Spatial/StereoDIBRSynthesizer.swift`、`IINAVision/Player/MpvPlaybackEngine.swift`
- 參考 **CineUltra** 等頂尖 visionOS 3D 播放器架構，在單一 `MTLCommandBuffer` 內執行兩個 GPU Compute Kernel（M2 GPU 總耗時約 0.4 ms），並搭配 `sws-allow-zimg=no`（停用慢速單執行緒 `zimg`、改用 ARM NEON `fast-bilinear`）與每幀 `CVMetalTextureCacheFlush` 維持高流暢度：
  1. **`smoothDepthKernel`（深度圖前處理）**：
     - 5 點十字空間濾波消除深度邊緣鋸齒。
     - 以 `p05`–`p95` 正規化後套用 **Smoothstep S 曲線**（`t * t * (3 - 2t)`）拉開前景人物與遠景的立體層次。
     - 於 GPU 私有紋理（`r16Float`）上執行時間指數移動平均（EMA），抑制影格間閃爍。
  2. **`synthesizeStereoDIBR`（雙眼視差合成 ＋ 即時色彩管理）**：
     - **色彩管線**：自動偵測 `libmpv` 回報的 `video-params/gamma` 與 `video-params/primaries`：
       - **SDR（BT.709 / sRGB）**：以 3 道快速多項式 MAD 指令將 sRGB 轉為線性空間（誤差 `< 0.0005`），消除 RealityKit 雙重 Gamma 造成的畫面泛白。
       - **HDR10（PQ ST 2084）與 HLG**：執行標準 EOTF 轉換並套用高光柔和壓縮（203 nits 漫反射白點映射至 0.80，高光平滑過渡至 1.0 不死白），同時將 **BT.2020** 廣色域透過色彩矩陣對應至線性 Rec.709。
     - **立體合成**：關閉 3D 時直接 1:1 寫入左右眼紋理；開啟 3D 時採用 **前景深度膨脹（3-tap dilation）＋ 3 次連續不動點反向位移疊代（Continuous Fixed-Point Backward Warp）**：
       $$\text{srcU}_{k+1} = \text{mix}\!\left(\text{srcU}_k,\; \text{clamp}\!\left(u - \text{eyeSign}\cdot(d_{\text{eff}} - \text{convergence})\cdot\text{maxDisp},\; 0,\; 1\right),\; 0.65\right)$$
       其中左眼 `eyeSign = +1`、右眼 `eyeSign = -1`（前景物體在左眼偏右、右眼偏左，雙眼自然匯聚於銀幕前方產生真出屏立體感）。
     - 全程為 $C^0$ 連續平滑函數，徹底消除橫條破圖與撕裂，並直接寫入 32-bit `rgba8Unorm` 雙眼 **`LowLevelTexture`** 以兼顧色彩飽和度與最低 GPU 頻寬負擔。

### 4. RealityKit 左右眼獨立渲染（CameraIndexSwitch）
- 檔案：`IINAVision/Resources/StereoCinemaMaterial.usda`、`StereoCinemaMaterial.reality`
- 使用 MaterialX 節點 `ND_realitykit_geometry_switch_cameraindex_color3` 搭配 `ND_image_color3`（`LeftTexture`、`RightTexture`）與 `ND_realitykit_unlit_surfaceshader`，並以 Xcode 內建 `realitytool compile` 預編譯為 visionOS 2.0 原生 `.reality` 資產。
- Vision Pro 渲染左眼畫面時採樣 `LeftTexture`，渲染右眼時採樣 `RightTexture`，在平面巨幕與弧形巨幕上皆呈現真正的雙眼立體 3D。

### 5. 同資料夾模糊檔名字幕自動比對、多編碼轉 UTF-8 與 CJK 字型備援
- 檔案：`IINAVision/Player/SubtitleAutoLoader.swift`、`IINAVision/Player/MpvPlaybackEngine.swift`
- **模糊檔名自動載入**：針對本機、SMB 與 WebDAV 影片所在資料夾掃描 `.srt / .ass / .ssa / .vtt / .sub / .sup / .idx / .smi`：
  1. 去除副檔名與常見解析度／編碼／語言雜訊詞（如 `1080p`、`BluRay`、`x264`、`TrueHD`、`cht` 等）。
  2. 進行子字串包含比對與關鍵字重疊率比對，同時驗證劇集編號（如 `S01E02`）避免多集影集誤載其他集的字幕。
  3. 依語言優先序（繁體中文 > 雙語 > 簡體中文 > 其他）排序，自動下載至本機快取並透過 `sub-add` 掛載。
- **防方框（`□□□`）編碼與內建字型雙重保障**：
  - 所有自動與手動載入的文字字幕檔在交給 `libmpv` 前，會自動偵測並將 **Big5-HKSCS／Big5／GB18030／GBK／UTF-16／Shift-JIS／EUC-KR** 轉碼為標準 UTF-8。
  - 由於 visionOS 系統目錄不開放 `PingFang.ttc` 給 `libass` 讀取，專案直接內建開源 **`NotoSansTC-Medium.otf`（`Noto Sans CJK TC`）**，啟動時以 `CTFontManagerRegisterFontsForURL(..., .process)` 註冊進 CoreText 並設定 `sub-fonts-dir`、`sub-font=Noto Sans CJK TC` 與 `sub-font-provider=auto`，讓 `libass` 首次查詢即直接命中內建繁簡中文全字庫（`< 0.1 ms`），徹底消除方框（`□□□`）與 CoreText 備援掃描造成的卡頓。

### 6. 區網 SMB 高速串流代理與極速跳轉流程（LocalSmbStreamProxy）
- 檔案：`IINAVision/Network/LocalSmbStreamProxy.swift`、`Packages/SMBClient/Sources/SMBClient/Connection.swift`、`IINAVision/Player/MpvPlaybackEngine.swift`
- 由於 `libmpv` 在 visionOS 上未內建原生 SMBv3 協定，本專案在 App 內部建立了一個高效能 `127.0.0.1` **HTTP/1.1 206 Partial Content 本機代理伺服器**，將 `libmpv` 的 HTTP Range 請求無縫橋接至區網 NAS 的 SMB2/3 共享檔案。
- 為解決傳統短連線代理造成的「開片慢、拉時間軸停頓、頻寬吃不滿」問題，代理層採用五項關鍵調度設計：
  1. **長駐復用 SMB 檔案句柄（`PersistentSmbFileHandle` Actor）**：每部影片只做**一次** TCP 連線、SMB2 協商、NTLM 登入、掛載共享與開檔；無論 `libmpv` 發出幾次檔頭／檔尾探測或快轉跳轉，都直接復用同一個已開啟的 `FileReader`，免除重複登入延遲。
  2. **SMB2 Large MTU（1 MB）＋ 雙端 `TCP_NODELAY` ＋ 6 秒逾時自動重連**：於內建修補版 `SMBClient` 的 `Negotiate.swift` 明確宣告 `SMB2_GLOBAL_CAP_LARGE_MTU`（讓 NAS 開放 **1 MB** 單次讀取而非預設 64 KB），並於連往 NAS 的 `Connection.swift` 與本機回環代理同時啟用 `TCP_NODELAY`（消除 25–40 ms Nagle 延遲）、1 MB `NWConnection.receive` 接收緩衝及 6 秒讀取逾時自動重連，徹底突破 2.2 MB/s 瓶頸。
  3. **首尾元資料記憶體快取 ＋ 漸進雙管線精確預讀**：代理內快取檔案前 256 KB（EBML/ftyp）與後 512 KB（Matroska Cues/moov）供 0 ms 命中；串流採 **64 KB → 256 KB → 1 MB** 漸進放大與 `readExact` 精確位元組補齊（發送第 N 塊給 `libmpv` 的同時背景預讀第 N+1 塊），避免短讀跳位失步並兼顧開片速度與高頻寬吞吐。
  4. **分級世代搶佔（Generation Preemption）**：`HEAD` 與 ≤ 2 MB 的短區間中繼資料探測**不中斷**既有播放串流；僅在新的長串流或拉時間軸跳轉時遞增 `activeGeneration`，讓舊串流立即讓路而不阻塞新位置讀取。
  5. **非阻塞指令＋頻寬禮讓**：`MpvPlaybackEngine` 全程以非阻塞 `mpv_command_async` 送出 `loadfile`／`seek`（搭配 `hr-seek=no`、`absolute+keyframes`、`cache-pause-initial=no`、`cache-pause-wait=0.15`），並於開片（4 秒）與快轉（2.5 秒）時自動通知 `VideoThumbnailCache.yieldForPlayback()` 暫停背景縮圖預載，將 100% NAS 頻寬留給影片載入。

```mermaid
sequenceDiagram
    participant UI as 控制介面 / 滑桿
    participant MPV as MpvPlaybackEngine (libmpv)
    participant Proxy as LocalSmbStreamProxy (127.0.0.1 · TCP_NODELAY)
    participant Handle as PersistentSmbFileHandle (Actor)
    participant NAS as 區網 NAS (SMB2/3 · 1MB 接收緩衝)
    participant Thumb as VideoThumbnailCache (背景縮圖)

    Note over UI,Thumb: 階段一：開片載入（僅登入 SMB 一次）
    UI->>Thumb: yieldForPlayback(4.0s) 禮讓 NAS 頻寬
    UI->>Proxy: registerStream(server, remotePath)
    Proxy-->>UI: http://127.0.0.1:PORT/stream/{token}/movie.mkv
    UI->>MPV: mpv_command_async("loadfile", proxyURL)

    MPV->>Proxy: GET Range: bytes=0- (開啟長串流 · gen = 1)
    Proxy->>Handle: ensureOpened()
    Handle->>NAS: TCP + SMB2 Negotiate + NTLM Login + Open FileReader (僅此一次)
    NAS-->>Handle: FileReader + fileSize (快取檔案大小)
    Proxy-->>MPV: HTTP 206 Partial Content
    Handle->>NAS: 首塊 128 KB 快速讀取
    NAS-->>Handle: 128 KB (含檔頭與首幀)
    Handle-->>Proxy: 回傳首塊
    Proxy-->>MPV: 立即送出首塊 (cache-pause-initial=no 瞬間出畫)

    Note over MPV,NAS: 階段二：雙管線並行預讀（邊送 N、邊向 NAS 預讀 N+1）
    par 送出第 N 塊給 libmpv
        Proxy-->>MPV: sendData(Chunk N, 1 MB)
    and 並行向 NAS 預讀第 N+1 塊
        Handle->>NAS: FileReader.read(Chunk N+1, 1 MB)
        NAS-->>Handle: 1 MB (單次 1 MB NWConnection.receive)
    end

    Note over UI,NAS: 階段三：使用者拉動時間軸快轉 10 分鐘（放手送出單次跳轉）
    UI->>Thumb: yieldForPlayback(2.5s)
    UI->>MPV: mpv_command_async("seek", targetSec, "absolute+keyframes")
    MPV->>Proxy: GET Range: bytes={newOffset}- (新長串流 · gen = 2)
    Proxy->>Handle: beginNewRequest() -> activeGeneration = 2 (舊 gen=1 立即退出)
    Note right of Handle: 免重新登入／免重開檔，直接沿用現有 FileReader
    Handle->>NAS: 單筆 SMB READ(newOffset, 128 KB)
    NAS-->>Handle: 128 KB (目標關鍵影格)
    Handle-->>Proxy: 回傳首塊
    Proxy-->>MPV: HTTP 206 + 128 KB (cache-pause-wait=0.15s 迅速恢復播放)
```

---

## 環境需求與建置方式

### 開發環境需求
- **macOS** + **Xcode 16.0 以上**（含 visionOS 2.0+ SDK）
- **Apple Vision Pro 實機**（或 Apple Silicon Mac 上之 visionOS Simulator）
- **XcodeGen**（若需修改 `project.yml` 重新產生專案）：`brew install xcodegen`

### 建置與部署步驟

1. **複製專案**
   ```bash
   git clone https://github.com/lennox0909/VPIMP.git
   cd VPIMP
   ```

2. **下載 Core ML AI 深度模型（約 48 MB，不需安裝 `git-lfs`）**
   ```bash
   chmod +x Scripts/download_depth_model.sh
   ./Scripts/download_depth_model.sh
   ```
   執行後會在 `IINAVision/Resources/Models/` 產生 `DepthAnythingV2SmallF16.mlpackage`。

3. **開啟 Xcode 並設定簽章**
   - 雙擊開啟 `IINA-Vision.xcodeproj`（Xcode 會自動透過 SwiftPM 下載 `MPVKit` 與 `SMBClient`）。
   - 點選左側根專案 `IINA-Vision` → Target `IINAVision` → **Signing & Capabilities** → 選取你的 Apple Developer **Team**（必要時可將 Bundle Identifier `io.iina.vision` 改為你的專屬 ID）。
   - 確認 Run Scheme 中已關閉 **Metal API Validation**（本專案 `.xcscheme` 已預設關閉，避免 `MoltenVK` 驗證斷言）。

4. **部署至 Apple Vision Pro**
   - 上方裝置選單選擇你的 Apple Vision Pro，按下 **`⌘R`** 建置並執行。
   - 首次搜尋區網時，請於頭顯中允許「**尋找並連線到區域網路上的裝置**」權限。

> **效能建議**：若想獲得最流暢的 3D 體驗，建議在 Xcode 選單 `Product → Scheme → Edit Scheme (⌘<) → Run → Info → Build Configuration` 切換為 **`Release`** 後再部署。

---

## 使用指南

1. **連線區網 NAS 與收藏最愛**：
   - 點選左側「**網路串流**」，系統會自動探索區網內的 SMB／WebDAV 裝置，點一下即可填入 IP 並輸入帳號密碼（SMB 共享資料夾可留空，連線後會自動列出所有磁碟）。
   - 點選任意磁碟或資料夾右側的 **★ 星號** 即可加入左側「**我的最愛**」，下次一鍵直達；「網路串流」也會自動記住上次停留的資料夾。
2. **播放影片與切換 2D / AI 3D / 4K 原畫**：
   - 點選影片即會開啟全透明自適應比例的 3D 播放視窗；於控制面板可即時切換 **「平面巨幕」／「弧形巨幕」**、開關 **「AI 2D → 3D」** 與 **「暗房調光」**、即時切換畫質上限（**`4K 原畫` / `2K` / `1080p`**），並微調 3D 景深強度與出屏／入屏焦點平面。
   - **原生環境沉浸**：直接轉動 Vision Pro 右上角的 **Digital Crown** 即可調整月球等系統環境的沉浸度。
   - **移動與縮放**：捏住播放畫面下方的視窗條可自由拖曳至空間任意位置（含躺平時拖到天花板），捏住四周任一角落即可等比例縮放大小；按下播放畫面的 `✕` 會立即停止播放並記憶進度。
3. **字幕與音軌**：
   - 同資料夾相符字幕會自動載入；也可隨時在底部控制列「**字幕**」選單中切換軌道或點選「**載入外掛字幕檔...**」手動匯入。
4. **觀看紀錄續播**：
   - 切換至左側「**觀看紀錄**」，點選任何曾經播放過的本機或 NAS 影片即可自動從上次進度續播，並完整還原倍速、音軌、字幕與 AI 3D 設定。

---

## 常見問題與排錯

- **Xcode 執行時出現 `_validateReplaceRegion` 斷言中斷**：
  請確認 `Edit Scheme (⌘<) → Run → Diagnostics` 中的 **Metal API Validation** 已取消勾選。
- **進入 3D 模式時右上角顯示「即時感知景深引擎（未匯入 Core ML 模型）」**：
  請確認已執行 `./Scripts/download_depth_model.sh`，並檢查 `IINAVision/Resources/Models/DepthAnythingV2SmallF16.mlpackage` 是否存在後重新編譯。
- **修改 `StereoCinemaMaterial.usda` 後如何重新編譯 `.reality`**：
  ```bash
  mkdir -p /tmp/StereoAssets.rkassets
  cp IINAVision/Resources/StereoCinemaMaterial.usda /tmp/StereoAssets.rkassets/
  xcrun realitytool compile --platform xros --deployment-target 2.0 \
    --output-reality IINAVision/Resources/StereoCinemaMaterial.reality \
    /tmp/StereoAssets.rkassets
  ```
