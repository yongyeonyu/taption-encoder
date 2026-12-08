---
id: 20261208-0944-posthog-usage-events
created_at: 2026-12-08T09:44+09:00
status: done
finished_at: 2026-12-08T23:40+09:00
commit: 4da10a8
title: 이미 붙은 PostHog SDK를 「오류 로그만」에서 「사용 흐름까지」로 넓히기 — app_open·screen_view·feature_used·perf
from: 비야
basis: 대표 직접 지시 (2026-12-08 오전) — 「우리 복희 엔코더를 비롯한 모든 개발 중인 앱에 포스트혹을 다 연결을 해서 사용자 패턴이나 로그나 오류나 이런 거 다 받았으면 좋겠는데」 / 같은 지시 「전부 브릿지에 추가해 줘」
---

## 0. 한 줄 요약

BOKKI Encoder는 **PostHog iOS SDK가 이미 붙어 있고**(`ProductAnalytics.swift`), 오류 로그와 구매 흐름만 보냅니다. SDK 설정이 지금 **모든 이벤트를 버리도록**(`config.setBeforeSend { _ in nil }`) 되어 있어, 이번에는 그 문을 **허용 목록 방식으로 열고** `app_open`·`screen_view`·`feature_used`·`perf`를 익명으로 보냅니다. **새 의존성·새 초기화·새 전송 경로는 만들지 않습니다.**

이 저장소의 2026-11-16 대표 결정(「앱 시작 이벤트는 보내지 않고, 사용 신호는 구매 흐름뿐」)은 **2026-12-08 대표 지시가 대체**합니다(부록 A). 그래서 코드 주석·`PRIVACY.md`·`PrivacyInfo.xcprivacy`의 「사용 이벤트 없음」 문구를 **같은 커밋에서** 고칩니다.

## 1. 근거와 경계

- 근거는 **2026-12-08 대표 직접 지시**입니다. 이 저장소는 **비공개**이고, `CLAUDE.md`는 「`main`에서 직접 작업, worktree·PR 없음, push는 verify 훅 통과, App Store Connect 기록 변경은 매번 대표 OK」를 정합니다. **ASC는 건드리지 않습니다**(8절 초안만).
- `CLAUDE.md` 「Code」: **새 Swift 파일은 `TaptionEncoder.xcodeproj/project.pbxproj`에 직접 등록**해야 합니다(동기화 그룹 없음). 안 하면 조용히 안 돌아갑니다.
- 이 지시는 새 컨트롤·새 설정 스위치를 만들지 않습니다. 수집은 토큰이 있으면 항상 켜짐(지금 방식 그대로), 고지는 문서로.

## 2. 지금 저장소에서 확인한 사실 (2026-12-08 09:45, `origin/main` `44b5acc`)

| 곳 | 지금 있는 것 | 이번에 볼 점 |
|---|---|---|
| `TaptionEncoder/Core/Diagnostics/ProductAnalytics.swift` | 주석에 「자동 오류 보고 + 구매 흐름뿐, **No app-launch events**」. `start(bundle:)`가 XCTest·토큰 없음을 거르고 `sink.start`, `log(_:_:attributes:)`, `purchaseEvent(_:attributes:)` | 여기에 **`event(_:_:)`를 더한다**(같은 sink를 통과) |
| 같은 파일 `PostHogAnalyticsSink.start` | `captureScreenViews = false`, `captureApplicationLifecycleEvents = false`, `captureElementInteractions = false`, `sessionReplay = false`, `preloadFeatureFlags = false`, `errorTrackingConfig.autoCapture = false`, `personProfiles = .never`, **`setBeforeSend { _ in nil }`**(모든 이벤트 폐기), `config.logs.*` + 로그용 `setBeforeSend` | **`setBeforeSend`만 허용 목록으로 바꾼다.** 화면·생명주기·리플레이·프로필 설정은 **그대로 끈 채** 둔다 |
| 같은 파일 `DiagnosticsRedactor` | 경로·URL·메일·파일 이름 정규식, 금지 키 조각(`path`·`file`·`name`·`url`·`title`·`user`…), `allowedKeys`(`$screen_name`·`error_domain`·`source_codec`·`output_codec` 등), `resolutionBucket` | **이 리다크터를 이벤트 속성에도 그대로 통과**시킨다. 새 마스킹을 만들지 않는다 |
| `Config/PostHog.xcconfig` | `POSTHOG_API_KEY =`(빈 값) + `#include? "PostHog.local.xcconfig"`. 로컬 파일은 무시 대상 | **키를 새로 넣지 않는다** |
| `TaptionEncoder/App/AppConfiguration.swift`·`Info.plist` | `POSTHOG_API_KEY`를 Info.plist에서 읽음 | 그대로 |
| `TaptionEncoder/PrivacyInfo.xcprivacy` | 수집: `OtherDiagnosticData` 하나, 목적 **앱 기능**, 신원 비연결·추적 아님. 주석에 「No usage events」 | 8절대로 고친다 |
| `TaptionEncoder/Features/*` | `Home`(가져오기·큐·저장), `Trim`, `Preview`, `Encoding`(모드 선택·진행·결과), `Store`(`StoreSheetView`), `PendingSave` | 5절 화면·기능 목록의 근거 |
| `TaptionEncoder/App/Purchases.swift`·`Features/Home/StoreSheetView.swift` | `purchaseEvent("started"|"finished"|"restore_finished"|"refund_scan"|"entitlement_checked"|"transaction_received")` | **이름·형식을 바꾸지 않는다**(지금 PostHog Logs로 감) |
| 저장소 상태 | SPM: `bokki-encoder-kit`·`SwiftVLC`·`GoogleMobileAds`·`GoogleUserMessagingPlatform`·`PostHog(posthog-ios, 3.59.3+)` | 의존성 추가 없음 |

- 앱은 **Google Mobile Ads**를 씁니다. 광고 SDK가 보내는 것과 우리 이벤트를 섞지 않습니다(9절).

## 3. 붙이는 방법

### 3.1 이벤트 문 열기 (핵심 한 곳)

`PostHogAnalyticsSink.start`의 설정에서 **딱 두 가지**를 바꿉니다.

```swift
// 이벤트 폐기를 허용 목록으로 바꾼다. 화면·생명주기·상호작용 자동 수집은 계속 끈 채.
config.setBeforeSend { event in
    guard ProductAnalytics.allowsEvent(event.event) else { return nil }
    event.properties = DiagnosticsRedactor.sanitizedAttributes(event.properties)
    return event
}
```

- `ProductAnalytics.allowsEvent(_:)`는 아래 4개 이름만 참으로 돌려줍니다: `app_open`, `screen_view`, `feature_used`, `perf`(그리고 필요하면 `error` — 4절). 그 밖의 이벤트는 지금처럼 **버립니다**.
- `captureScreenViews`·`captureApplicationLifecycleEvents`·`captureElementInteractions`·`sessionReplay`·`personProfiles = .never`는 **한 글자도 바꾸지 않습니다**.

### 3.2 보내는 함수

`ProductAnalytics`에 얇은 함수를 더하고, sink 프로토콜(`ProductAnalyticsSink`)에도 `capture(_:_:)`를 추가해 시험에서 recorder로 바꿔 끼울 수 있게 합니다.

```swift
static func event(_ name: String, attributes: [String: Any] = [:]) {
    guard allowsEvent(name) else { return }
    sink.capture(name, DiagnosticsRedactor.sanitizedAttributes(attributes))
}
```

- `PostHogAnalyticsSink.capture`는 `PostHogSDK.shared.capture(name, properties: props)`를 부릅니다.
- `start`가 이미 XCTest를 거르므로 시험에서는 SDK가 뜨지 않습니다. **시험은 recorder sink로**.

### 3.3 언제 보내나

- `app_open`: 앱 콜드 스타트 1회(`TaptionEncoderApp.init` 뒤 첫 화면). `launch_ms`·`is_first_open`·`entry`(direct·open_in·share_extension·recent).
- `screen_view`: `Home`·`Trim`·`Preview`·`EncodeMode`·`EncodingProgress`·`OutputSummary`·`Store`·`Settings`·`PendingSave`가 처음 보일 때.
- `feature_used`: 5절 표.
- `perf`: 인코딩 1건, 소스 열기(프로브), 첫 프레임, 병합.
- `error`: 지금 `ProductAnalytics.log(.error, "encoding failed"…)`가 남는 자리는 **로그로 그대로 두고**, 같은 자리에서 `error` 이벤트를 한 건 더 보냅니다(로그와 이벤트는 다른 제품이라 각각 남겨야 나중에 한 화면에서 비교됩니다).

## 4. 공통 스키마 (다른 BOKKI 앱과 같은 이름·같은 속성)

| 이벤트 | 언제 | 필수 속성 |
|---|---|---|
| `app_open` | 콜드 스타트로 처음 전면 | `launch_ms`, `is_first_open`, `build_channel`, `entry` |
| `screen_view` | 화면이 처음 보임 | `screen`, `from_screen`, `stay_ms` |
| `feature_used` | 기능이 끝남 | `feature`, `action`, `result`(ok·fail·cancel), `value_bucket`, `resolution_bucket`, `codec` |
| `perf` | 오래 걸리는 작업이 끝남 | `operation`, `duration_ms`, `size_bucket`, `resolution_bucket`, `result` |
| `error` | 사용자에게 실패가 보임 | `error_domain`, `error_code`, `error_type`, `feature` |

모든 이벤트: `app: "bokki-encoder"`, `schema: 1`, `app_version`, `build`, `build_channel`, `locale`, `$process_person_profile: false`. (SDK가 `$os`·`$device_model`을 자동으로 붙입니다 — 그대로 둡니다.)

- **구매 흐름 이벤트는 지금 이름(`purchase: started` 형식의 로그)을 바꾸지 않습니다.** 이벤트로 옮기지도 않습니다(지금 Logs 대시보드·이력 보존).
- `distinct_id`는 SDK 기본 익명 값 그대로 둡니다(사람 프로필 없음). 설치 단위 값을 직접 만들지 않습니다.

## 5. 이 앱에서 보낼 이벤트 (닫힌 목록)

### `screen_view.screen`
`home` · `trim` · `preview` · `encode_mode` · `encoding_progress` · `output_summary` · `store` · `settings` · `pending_save`

### `feature_used.feature` / `action`
| feature | action | 붙일 것 |
|---|---|---|
| `import` | `photos`·`files`·`photo_video` | `value_bucket`=가져온 항목 수, `result` |
| `queue` | `reorder`·`remove`·`merge` | `value_bucket`=큐 길이 |
| `source` | `open`·`probe_fail` | `source_codec`, `result` |
| `trim` | `apply`·`reset` | `duration_bucket` |
| `mode` | `select` | `mode`=hw·sw·auto |
| `encode` | `start`·`cancel`·`finish`·`fail` | `codec`(source→output), `resolution_bucket`, `duration_bucket`, `mode`, `route`=hw·sw·hw_sw |
| `save` | `photos`·`files`·`share` | `size_bucket`, `result` |
| `pending_save` | `recovered`·`discarded` | — |
| `store` | `open`·`restore` | — (구매 자체는 지금 `purchase:` 로그가 답한다) |

### 성능(`perf.operation`)
`encode`(`duration_ms`, `duration_bucket`, `resolution_bucket`, `route`) · `source_probe` · `first_frame` · `merge`

- `duration_bucket`은 **영상 길이** 구간(예: `~10s`, `~30s`, `~1m`, `~5m`, `~15m`, `15m+`)입니다. 실제 초를 넣지 않습니다.

## 6. 오류·성능 — 지금 파이프라인 유지

- 지금의 로그 파이프라인(`log(.warn/.error/.fatal)` → PostHog Logs, `shouldSendLog`로 info 이하 차단, `errorFlushDelay`·rate limit)은 **손대지 않습니다**. 이번 이벤트는 **별도 이름·별도 문**으로 지나갑니다.
- `errorTrackingConfig.autoCapture`는 **끕니다**(지금 값 유지). 오류는 `error` 이벤트와 기존 로그 두 곳으로 남깁니다 — 실행 흐름을 바꾸지 않는 쪽이 이 앱에서는 안전합니다(인코딩 실패는 로그에 이미 상세가 있음).
- 이벤트 폭주 방지: `feature_used`·`perf`·`error`는 **분당 120건 상한**. 넘으면 버리고 로그에 1줄.

## 7. 개인정보 경계

**절대 넣지 않는 것**: 파일 이름·폴더·경로·URL, 프로젝트/앨범 이름, 영상·사진 내용, 사용자가 쓴 글(파일명·메모), 위치, 연락처, Apple ID·거래 ID·가격.
- 지금 `DiagnosticsRedactor`가 이 규칙을 이미 강제합니다. **이벤트 속성도 반드시 같은 함수를 통과**시키십시오(3.1절). 새 속성을 더할 때 `allowedKeys`/`blockedKeyFragments`에 걸리는지 시험으로 확인.
- 세션 리플레이·자동 화면 이름·요소 상호작용은 **끕니다**(편집 화면에 영상이 담김).
- 화면 이름은 `Screen` enum으로만(5절). 뷰 컨트롤러 이름을 그대로 쓰지 않습니다.

## 8. 문서·라벨 (같은 커밋)

1. **`ProductAnalytics.swift` 머리 주석**: 「No app-launch events」·「The only usage signal is the purchase flow」를 **2026-12-08 대표 지시로 바뀐 규칙**으로 다시 씁니다(사용 흐름 4종 + 오류 로그, 자동 수집·리플레이 없음).
2. **`TaptionEncoder/PrivacyInfo.xcprivacy`**: ① `OtherDiagnosticData` 목적에 `NSPrivacyCollectedDataTypePurposeAnalytics` 추가 ② `ProductInteraction` 신고 추가(신원 비연결·추적 아님·목적 앱 기능 + 분석). 주석의 「No usage events」를 고칩니다.
3. **`PRIVACY.md`**(또는 이 저장소의 개인정보 문서): 「오류 보고·구매 진단만」이라고 적힌 줄을 「오류 보고·구매 진단 + 익명 사용 기록(화면 진입·기능 사용·성능)」으로. 사이트 `/privacy/encoder/`는 다른 저장소라 이 세션에서 고치지 않고 회신에 「사이트 문구 갱신 필요」를 적습니다(비야가 별도 지시서로 올림).
4. **App Store 개인정보 라벨**: 지금 라벨(광고 데이터·기기 ID·기타 진단 데이터)과 새 항목(제품 상호작용)이 어긋나는 부분을 **읽어서 초안만** 회신에 적습니다. **ASC는 고치지 않습니다**(`CLAUDE.md` 「Ask first」).
5. `docs/development.md`에 이벤트 목록·문 여는 방법을 한 절로(장문 금지, `ProductAnalytics.swift`를 가리키게).

## 9. 비용·샘플링

- 같은 PostHog 프로젝트(미국)를 BOKKI 앱들이 같이 씁니다. `app: "bokki-encoder"`가 반드시 붙어야 합니다.
- **Logs와 Events는 다른 제품**입니다. 이번 작업은 Events 사용량을 늘리므로, 한도(제품별 월 한도) 안에서만 쓰고 **유료 전환·한도 상향 금지**.
- 샘플링: 이벤트 100%, 세션 리플레이 0%. `screen_view`가 월 20만 건을 넘으면 그때만 50%로 낮추고 회신에 적습니다.
- 광고 SDK가 보내는 이벤트는 우리 것이 아닙니다. PostHog에서 `app = bokki-encoder`로 걸러 우리 것만 보이는지 확인하십시오.

## 10. 하지 말 것

- `captureScreenViews`·`captureApplicationLifecycleEvents`·`sessionReplay`·`personProfiles`를 켜지 않습니다. `setBeforeSend`를 `{ _ in ... }`가 아닌 **전부 통과**로 바꾸지 않습니다(허용 목록만).
- 로그 파이프라인(`config.logs.*`, `shouldSendLog`, rate limit, `errorFlushDelay`)을 바꾸지 않습니다.
- 구매 흐름 이벤트의 이름·형식을 바꾸지 않습니다.
- 키를 새로 만들거나 커밋되는 파일에 넣지 않습니다.
- ASC·TestFlight·배포·`scripts/verify.sh` 수정을 하지 않습니다.
- 2026-11-16 결정 문구를 지우기만 하고 새 근거를 남기지 않는 것(부록 A를 그대로 옮겨 적으십시오).

## 11. 확인 기준 (이것이 되면 끝)

1. 키가 있는 Debug 빌드에서 앱을 켜면 `app_open` 1건이 Events에 도착한다(Logs 화면이 아니라 **Events**에서).
2. 홈 → 가져오기 → 자르기 → 모드 선택 → 인코딩 → 결과 화면이 `screen_view` 5건으로 순서대로 도착한다.
3. 인코딩 1건을 끝내면 `feature_used`(`encode`/`finish`/`ok`)와 `perf`(`encode`)가 도착하고, 속성에 **파일 이름·경로가 없다**(이벤트 원문 확인).
4. 인코딩을 일부러 실패시키면 기존 **오류 로그**와 새 **`error` 이벤트**가 각각 1건 도착한다.
5. 허용 목록 밖 이벤트(예: SDK가 만들려는 `$screen`·`$autocapture`)가 **0건**이다.
6. `TaptionEncoderTests`의 기존 시험이 그대로 통과하고, 새 시험 최소 4건(허용 목록, 리다크터 통과, 구매 이벤트 불변, XCTest에서 SDK 미기동).
7. 새 Swift 파일이 `project.pbxproj`에 등록돼 있고, 시험이 실제로 실행됐다(xcresult에서 실행 수 확인 — 0건이면 실패).
8. `PrivacyInfo.xcprivacy`·`PRIVACY.md`·`ProductAnalytics.swift` 주석이 8절대로 바뀌었다.
9. 커밋 메시지에 「무엇을 검증했고 무엇을 안 했는지」를 적었다(`CLAUDE.md`). 실기기 확인은 `docs/`의 해당 목록에.

---

## 부록 A. 바뀌는 결정 문구 (그대로 옮겨 적으십시오)

이 저장소의 지금 결정:

> Always on when a token is present (owner's decision, 2026-11-16): there is no in-app switch, and the collection is disclosed in the privacy policy and App Store privacy label.
> No app-launch events. The only usage signal is the purchase flow.

바뀐 결정(2026-12-08, 대표 지시):

> **Owner decision 2026-12-08 (PHG1208A01)**: usage events are collected too — app launch, screen entry, feature use (with outcome), and durations for long operations — alongside the existing error logs and purchase diagnostics. Automatic capture is still off (screen names come from a closed list; lifecycle, element interactions and session replay stay disabled), nothing typed by the user, no file name or path, and no person profile. Always on when a token is present; disclosed in the privacy policy and App Store privacy label.

## 부록 B. 참고

- `CLAUDE.md`(main 직접 작업·verify 훅·pbxproj 등록·ASC 대표 OK), `docs/development.md`
- `TaptionEncoder/Core/Diagnostics/ProductAnalytics.swift` — 리다크터·로그 문·구매 이벤트
- `TaptionEncoderTests/CodecRoutePlannerTests+Analytics.swift` — 분석 시험 방식
- 같은 패턴의 자매 앱: `BOKKI-CAM`의 `ShotGuide/ProductDiagnostics.swift`

## 클로드 코드 회신

- 처리: 일부 (핵심 문·스키마·화면·인코딩·오류는 완료, 기능 이벤트 일부는 다음 지시서로)
- 끝: 23:40 (KST)
- 커밋: `4da10a8` 작업, 이 문서 이동 커밋
- 바꾼 파일: `Core/Diagnostics/ProductAnalytics.swift`(허용 목록 `setBeforeSend`, `event`·`featureUsed`·`perf`·`appOpened`·`screenAppeared`, 공통 속성, 분당 120건 상한, 구간 함수, `.analyticsScreen` 수식어, 부록 A 결정 문구), `Core/Encoding/EncoderService.swift`(encode start·finish·cancel·fail + perf), `TaptionEncoderApp.swift`(app_open), 화면 8곳(home·trim·preview·store·settings·encoding_progress·output_summary·pending_save), `StoreSheetView.swift`(store open·restore), `HomeViewModel+SaveFinalization.swift`(save photos), `PrivacyInfo.xcprivacy`(분석 목적 + Product Interaction), `docs/development.md` §5, 시험 7건 추가·1건 보강
- 검증: 시뮬레이터 `CodecRoutePlannerTests` 568건 중 566 통과. 실패 2건은 `$process_person_profile` 키가 리다크터의 `file` 조각에 걸린 것이라 허용 키로 고치고 해당 시험만 다시 돌려 통과. Mac 앱 빌드 통과. 키가 든 Debug 빌드로 PostHog Events 도착 확인(11절 1~5) 안 함. 실기기 확인 안 함
- 아직 안 붙인 것: `import`·`queue`·`source`(probe)·`trim apply/reset`·`mode select`·`pending_save recovered/discarded`, `encode_mode` 화면(독립 화면이 없음), perf `source_probe`·`first_frame`·`merge`
- 남은 것·확인 필요:
  - 이 저장소에 `PRIVACY.md`가 없음. 사이트 `/privacy/encoder/` 문구 갱신 필요(다른 저장소)
  - App Store 개인정보 라벨 초안(대표 확인 필요, ASC 미변경): 지금 광고 데이터·기기 ID·기타 진단 데이터 → 「제품 상호작용(Product Interaction)」 추가, 신원 비연결·추적 아님·목적 앱 기능+분석. 「기타 진단 데이터」 목적에 분석 추가
  - Mac 앱도 `ProductAnalytics`·`EncoderService`를 같이 써서 인코딩 이벤트를 보냄. Mac 앱에는 개인정보 매니페스트가 없고 Mac 라벨도 같은 갱신이 필요
  - 이 변경이 들어간 빌드를 내기 전에 위 라벨이 먼저 바뀌어야 함
