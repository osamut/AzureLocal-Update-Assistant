# Azure Local Update Assistant

> **重要**: 本ツールは Microsoft の正式なツールではありません。サポートも動作の保証もありません。自己責任でご利用ください。

Azure Local のクラスター更新を、**事前チェック → ソリューション更新 → Extension の状態確認** の順に進めるための運用支援ツールです。ブラウザーの画面で、更新してよいかの判定、更新の進み具合、Azure Arc Extension のエラーを確認できます。

- **exe ファイル 1 つ**で実行できます。インストールは不要です。※ 実行すると、同じ場所にプログラムと設定を保存するフォルダーを作ります。
- 画面は、ツールを動かしている PC のブラウザー (`http://127.0.0.1:44592/`) で開きます。外部のサーバーやデータベースは使いません。
- ノードの情報は PowerShell リモートで取得します。Azure への接続は「③ Extension の状態」だけです。

> **免責**: 本ツールは個人が作成したもので、**Microsoft の正式な製品やツールではありません**。**Microsoft からのサポートはありません**。**動作の保証もありません**。利用は自己責任でお願いします。本番環境で使う前に、必ず検証環境で十分にご確認ください。

## 画面

画面の画像は、名前や IP アドレスを架空の値に置き換えています。

| ① 事前チェック | ② 更新作業 |
|---|---|
| ![事前チェック](docs/images/01-check.png) | ![更新作業](docs/images/02-update.png) |
| **③ Extension の状態** | **アーキテクチャー確認** |
| ![Extension の状態](docs/images/03-extension.png) | ![アーキテクチャー確認](docs/images/04-architecture.png) |

## 必要なもの

| 項目 | 内容 |
|---|---|
| 実行する PC | クラスターと同じドメインに参加した管理用の Windows (Windows PowerShell 5.1) |
| ユーザー | クラスターの全ノードを管理できるドメイン ユーザー |
| 通信 | 全ノードへの PowerShell リモート (WinRM) |
| 対象 | Azure Local (ソリューション更新を使うクラスター) |
| ③ を使う場合 | Azure パブリック クラウドへのサインインと、クラスターのリソースを参照できる権限。修復には Extension を変更できる権限 |

## 使い始める

1. [Releases](../../releases) から `AzureLocalUpdateAssistant.exe` をダウンロードします。
2. 管理用 PC の書き込めるフォルダー (例: `C:\Tools\AzureLocalUpdateAssistant`) に置きます。
3. ダブルクリックします。黒いウィンドウが開き、ブラウザーに画面が表示されます。**黒いウィンドウは閉じないでください** (閉じるとツールが終了します)。
4. 「**接続設定**」を開き、クラスター名を入力して「**接続テストして切り替える**」を押します。ノードは自動で取得します。
5. 情報の取得に 1〜2 分かかります。終わると「① 事前チェック」に結果が表示されます。

exe には署名がないため、Windows の SmartScreen の警告が出ることがあります。

![接続設定](docs/images/05-settings.png)

## 操作手順

### ① 事前チェック — 更新してよいかを確認する

1. 上部の「**更新準備状況の総合判断**」を確認します。
2. 「対処が必要」の項目があれば、「**NG のとき管理者がすること**」に沿って直します。
3. 直したら「**再確認**」を押します。これはツール独自の簡易な確認で、公式の判定は変わりません。
4. 公式の判定を更新するには、画面から公式チェックを実行します。数十分かかることがあります。

### ② 更新作業 — ソリューション更新を実行する

1. 「**更新の一覧**」で対象の更新を選び、「**準備**」を実行します。
2. 準備が終わったら「**インストール**」を実行します。実際に `Start-SolutionUpdate` が動きます。
3. 進み具合、ノードごとの仮想マシンと役割、ストレージの状態を確認します。
4. 失敗して止まった場合は、原因に対処してから「**中断したところから再実行**」を押します。自動では再実行しません。

公式の更新手段は Azure Portal (Azure Update Manager) と PowerShell です。このようなサードパーティ ツールからの更新は Microsoft のサポート対象外です。

### ③ Extension の状態 — 版とエラーを確認する

Azure へのサインインが必要です。

1. 「接続設定」の「**Azure 接続設定**」で、「ノードから自動取得」を押して接続先を保存します。
2. 同じ場所で、ブラウザーまたはデバイス コードでサインインします。サインインはツールを終了すると消えます。
3. 「③ Extension の状態」を開きます。
   - **エラーの対応**: エラーがある Extension だけに、修復の操作が表示されます。エラーの記録から分かることと、ノードの今の状態を確認できます。
   - **バージョンと更新状況**: 全 Extension の版、公開中の版、自動アップグレードの設定、状態の一覧です。
   - 画面の下: クラスター API (Azure Portal の表示) と、ノードの API から取得した情報の比較です。

**Extension の版は、② のソリューション更新で上げます。** [個別の更新はサポートされていない](https://learn.microsoft.com/azure/azure-local/update/about-updates-23h2)ため、このツールからはアップグレードしません。

エラーの原因の特定と対処は行いません。表示された事実と「エラーの原文」をもとに、サポートに相談してください。「**社内の AI に聞く文章を作る**」は質問文を作るだけで、送信はしません。名前や IP アドレスは置き換えますが、送る前に内容を確認してください。

| 操作 | 内容 |
|---|---|
| 再適用して修復 | 同じ版の設定をもう一度適用します |
| アンインストールして再インストール | **テスト環境専用**です。必須の Extension の削除はサポートされていません |

### 補足情報

不具合が多い箇所、手順のエラー、所要時間、操作の記録を確認できます。サポートに提出する報告ファイルもエクスポートできます (自動では送信しません)。

## 起動オプション

```powershell
.\AzureLocalUpdateAssistant.exe -nodes NODE1,NODE2 -ask-credential
```

| オプション | 説明 |
|---|---|
| `-nodes` | クラスター名またはノード名 (カンマ区切り)。画面で保存した接続設定がある場合は、そちらを優先します |
| `-port` | 画面のポート番号 (既定 44592) |
| `-ask-credential` | ノードに接続するユーザー名とパスワードを起動時に入力します |
| `-no-browser` | ブラウザーを自動で開きません |
| `-version` | 版を表示します |

## 保存されるファイル

exe と同じ場所の `AzureLocalUpdateAssistant-files` に保存します (書き込めない場合は `%LOCALAPPDATA%`)。

- 接続設定、チェックの履歴、操作の記録、ログ。**構成情報が含まれます**。共有するときは注意してください。
- パスワードと Azure のトークンは保存しません。
- 新しい版の exe に置き換えても、設定と履歴は残ります。
- `error-guide.json` と `rules.json` は編集できます。編集したファイルは、版を上げても上書きしません。

止まった場合は `server.log`、情報の収集エラーは `last-errors.txt` を確認してください。

## 注意

- **テスト用の非サポートな操作が含まれます** (チェック結果の書き換え、必須の Extension の再インストール)。本番環境では使わないでください。
- 二重操作の防止は、このツールの中だけです。複数の端末や利用者の間の排他制御はありません。
- 報告ファイルの伏せ字は完全ではありません。共有する前に中身を確認してください。

## ソースからのビルド

Go 1.22 以上が必要です。

```powershell
go test ./...
go build -trimpath -ldflags "-s -w -X main.version=v1.0.0" -o AzureLocalUpdateAssistant.exe .
powershell -NoProfile -ExecutionPolicy Bypass -File .\tests\collector-fixtures.ps1
```

exe を使わずに、`Start-Assistant.cmd` から起動することもできます。仕組みの説明は `AzureLocal-Update-仕組み.pptx` を参照してください。

## 参考

- [PowerShell で Azure Local を更新する](https://learn.microsoft.com/en-us/azure/azure-local/update/update-via-powershell-23h2)
- [正常性チェックの失敗への対処](https://learn.microsoft.com/en-us/azure/azure-local/manage/troubleshoot-health-check-failures)
- [Azure Local の Extension 管理](https://learn.microsoft.com/en-us/azure/azure-local/manage/arc-extension-management)
