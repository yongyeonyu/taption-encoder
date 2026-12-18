# BOKKI Encoder 로컬 AI 에이전트

이 개발판은 한 Mac에서 한 프로세스와 한 에이전트를 연결한다. 평소 실행하면 에이전트가 비활성화된다. 기존 앱을 종료하기 전에 변환이 끝났는지 확인한다. 외부 계정, Plan 릴레이, 단톡방, 피클에는 연결하지 않는다.

## 연결

- 로컬 MCP 클라이언트에서 이 빌드의 앱 내부 실행 파일을 명령으로 등록하고 인수로 `--encoder-mcp` 하나를 전달한다. stdout은 JSON-RPC, stdin은 개행으로 구분하는 JSON 요청이다. 다른 앱 실행 인수를 추가하지 않는다.
- 로컬 HTTPS를 사용하려면 Node.js 22 이상과 127.0.0.1을 포함한 신뢰 가능한 TLS 인증서가 필요하다. 앱을 먼저 직접 실행하지 않는다. 소유자 터미널에서 아래 명령을 실행하면 브리지가 앱을 시작한다. 이름, read 또는 write, 이용 시간(분), 포트를 지정한다.

```sh
node MacApp/Agent/bridge.mjs "$ENCODER_EXECUTABLE" "$CERT_PEM" "$KEY_PEM" LocalAgent write 30 9443
```

초대 링크는 한 번만 표시된다. GET /invite는 안내만 반환한다. 초대받은 로컬 클라이언트가 10분 이내에 주소의 # 뒤 값을 JSON code 필드로 POST /exchange에 한 번 보낸다. 반환된 access_token은 클라이언트 키체인에 보관하고 /mcp 또는 [REST](openapi.json) 호출 시 Authorization 헤더에 Bearer 방식으로 넣는다. 키와 초대 링크를 로그나 대화에 남기지 않는다. 서버에는 세션 동안 해시만 둔다. Ctrl+C로 세션을 회수하며 재발급 시 새 세션을 시작한다. 이 과정에 단톡방의 개인 주소를 이용하지 않는다.

CLI는 키체인의 값을 파이프로 받는다. 서비스 이름과 계정은 클라이언트가 키를 보관할 때 지정한 값이다.

```sh
security find-generic-password -s BOKKIEncoder -a LocalAgent -w | node MacApp/Agent/client.mjs "$CERT_PEM" 9443 list_presets
```

## 권한과 순서

1. list_presets로 해상도 키, 코덱, 컨테이너를 확인한다. recommend_preset은 source, share, compatibility 목표별 규칙을 사용한다. preview_encode는 설정 요약만 반환한다. 영상 분석과 렌더링은 포함하지 않는다.
2. 사용자가 앱에서 파일이나 폴더를 선택하고 저장 위치를 정한다. 메뉴에서 AI 에이전트 요청 허용을 켠다. 직접 실행한 stdio는 이 프로세스의 입력 파이프를 신뢰하므로 신뢰하는 클라이언트에서만 사용한다.
3. list_videos에서 대기열 위치로 영상 한 개의 video_id를 확인한다. 순서를 바꿔도 같은 ID가 같은 영상을 가리킨다. write 세션의 request_encode에 고유한 UUID id, video_id와 codec, resolution, format을 전달한다. 예시는 `{"video_id":"2eaaf363-4314-4abe-a581-3775cfa3bb2d","id":"7283e829-c57c-4272-892c-05765f9ef036","codec":"hevc","resolution":"hd720","format":"mp4"}`이다. 같은 요청은 같은 id로 재시도한다. 승인 대기는 한 번에 하나, 세션당 100건이다.
4. Mac의 AI 버튼에서 대기열, 설정, 대상, 비용을 확인한다. 거절이 기본이다. 유효 시간은 5분이다. 선택이나 설정이 달라져 stale이 되면 새 UUID로 다시 요청한다. 승인은 로컬 사용자만 할 수 있다. 승인 뒤 취소는 앱에서 한다.
5. get_command_results에 id를 전달해 pending, running, applied, failed, cancelled, rejected, stale, expired를 확인한다. get_changes에 문자열 after를 처음에는 "0", 이후에는 next_cursor로 전달한다. BOKKIBYOA의 AgentChangePage로 순서를 검사한다. REST 폴링 시 같은 결과에는 If-None-Match와 ETag를 사용할 수 있다. 연결을 종료해도 승인 후 이미 시작된 변환은 유지된다.

CAM·Filter 연동에서 색상 참조 또는 이미 적용한 룩의 처리를 유지해야 한다면 MOV를 지정한다. MP4 출력에서는 이 태그가 누락될 수 있다. 요청은 지정한 영상 한 개에만 적용되며, 나머지 대기열과 사용자가 설정해 둔 기본 변환 옵션은 유지된다. 영상 이름만으로 기기 안을 검색할 수 없다. 대상이 모호하면 사용자가 앱에서 대기열 위치를 확인한 후 요청한다.

앱 밖으로 파일명, 경로, 원본, 사진 식별자, 구입 정보, 별 잔액을 제공하는 도구는 없다. 파일 추가·삭제, 순서 변경, 저장 위치, 구매·복원, 공유·외부 전송, 승인과 취소는 사용자 전용이다. 세션 정보는 앱 재시작 시 사라진다. 상시 서버, WebSocket, 기기 간 동기화, OAuth, 운영 키 발급, iOS 앱의 원격 수신은 미지원이다. iOS의 로컬 제안 수신은 아래 절차를 따른다.

## 연결 후보와 검증 범위

| 클라이언트 | 대조한 문서 | 현재 확인 범위 |
|---|---|---|
| Codex | [stdio와 HTTP](https://developers.openai.com/codex/mcp) | 로컬 등록 후보 |
| Claude Code | [로컬·원격 MCP](https://code.claude.com/docs/en/mcp) | 로컬 등록 후보 |
| Gemini CLI | [httpUrl과 로컬 명령](https://geminicli.com/docs/tools/mcp-server/) | CLI만 검토. Gemini 웹은 미검증 |
| Claude 및 Desktop | [원격 커넥터](https://support.claude.com/en/articles/11175166-get-started-with-custom-connectors-using-remote-mcp) | 원격 서비스에서 Mac 루프백에 접근 불가 |
| ChatGPT | [사용자 지정 MCP](https://developers.openai.com/api/docs/guides/custom-mcp-server) | 원격 연결·GPT Actions 미검증 |
| Manus | [커넥터](https://manus.im/features/connectors) | 원격 연결 미검증 |
| 피클 | 로컬 초대 교환 계약 | 실계정 인증 및 앱 왕복 미검증 |

공급사 계정으로 인증·조회·쓰기·승인·회수 검사를 실행하지 않았다. 로컬 테스트는 임시 TLS 인증서와 가짜 도구로 인증을 시험한다. 앱 내부의 승인 및 파일 변환은 별도 Debug 검사로 확인한다. 공용망에 이 서버를 노출하지 않는다.

## iPhone · iPad에서 한 편 요청 받기

1. Encoder에서 영상 한 편을 열고 출력 설정에서 **BYOA · AI 변환 요청**을 누른다. 폴더나 여러 편을 처리하는 동안에는 요청을 받지 않는다.
2. **영상 ID 복사 (5분 유효)**를 눌러 사용할 에이전트에 전달한다. 이름, 경로, 영상 자체를 제공할 필요가 없다. 출력 설정 화면을 열어 둔다.
3. 에이전트에 다음과 같이 요청한다.

   > 이 영상 ID로 H.265 720p MP4 변환을 제안해 주세요. JSON 객체만 반환해 주세요. id는 새 UUID, video_id는 받은 영상 ID, codec은 hevc, resolution은 hd720, format은 mp4입니다.

4. 응답을 요청 JSON에 붙여넣어 확인하거나, 단축어에서 에이전트의 텍스트 출력을 **BYOA 변환 요청 확인**의 입력으로 연결한다. 단축어가 반환하는 pending은 검토를 기다린다는 뜻이다.
5. 파일명과 출력 설정을 확인하고 **설정 적용 후 검토**를 누른다. 기존 변환 화면에서 최종 설정과 별 사용량을 확인하고 사용자가 직접 변환을 시작한다. 취소 또는 화면 닫기로 요청을 버릴 수 있다.

앱은 공용 BOKKIBYOA의 AgentProposal에 요청과 대상 ID를 묶는다. 동일 세션에서 사용한 명령 ID는 다시 실행하지 않는다. 사용자 선택이 바뀌거나 시간이 지나면 새 ID가 필요하다. iOS 진입점은 사용자가 전달한 제안만 받고 원격 사용자를 인증하지 않는다. 에이전트 이름이나 발신자를 신뢰하지 않는다. 원격 MCP 수신, 백그라운드 수신, 완료 결과의 자동 회송은 지원하지 않는다.

## 2026-12-18 검증 범위

- Codex CLI와 Mac 격리 Debug 앱의 실제 MCP 연결로 조회·미리보기·허용 전 거부를 확인했다. 별도 합성물 전용 시험에서 list_videos → request_encode → get_command_results가 applied를 반환했다. ffprobe로 HEVC 1280×720, 30000/1001, 30프레임, AAC를 확인했다. 자동 승인은 settingscheck 번들의 Debug 시험에서 고정한 합성 파일과 설정에만 사용했다.
- iPhone 11 Pro와 iPad Pro에서 각 시험 앱이 발급한 새 ID를 USB 시험 도구로 받아 Codex CLI가 각 요청을 생성했다. ID와 설정만 사용했다. USB로 응답을 시험 앱에 넣고 App Intent의 perform을 호출해 모의 승인과 하드웨어 변환을 검사했다. 두 기기에서 720p, 30→30프레임과 오디오 한 트랙을 확인했다. 실제 단축어 앱 조작·원격 수신·사용자 탭 검증은 남아 있다.
- rc.3 패키지 적용 후 두 기기 각각 저장된 합성 요청 재생 및 미인증 차단 두 검사를 통과했다. Mac 설정과 승인 검사도 통과했다. 중앙 허브는 제품 로그인 서버와 운영 호스트가 없어 비활성 상태다. EncoderHub의 list_presets 후보·미리보기·승인·상태 조회 코드는 중앙 서버에 연결해 검증하지 않았다. 해당 도구는 영상을 변환하지 않는다. 중앙에서 실제 변환 요청을 받으려면 별도의 실행 권한과 제품별 인증 경로가 필요하다.

## 진행률과 취소

Mac은 동일 요청의 UUID를 id로 전달해 get_progress로 진행률을 조회한다. get_command_results는 기존 상태 문자열을 그대로 반환한다. 쓰기 권한이 있는 에이전트만 request_cancel을 요청할 수 있다. 대상은 해당 세션에서 승인해 실행 중인 단일 영상으로 한정된다. 사용자가 AI 메뉴에서 취소를 확인할 때까지 변환은 계속된다.

iPhone·iPad는 단축어 **BYOA 변환 상태 확인**과 **BYOA 변환 취소 요청**에 처음 요청한 id를 전달한다. video_id는 영상 선택에만 쓰인다. 같은 앱 실행 중 요청 상태를 조회할 수 있다. 종료 후 상태 복구와 원격 자동 회신은 지원하지 않는다.

| 상태 | 의미 |
|---|---|
| pending / awaitingStart | 설정 검토 대기 / 설정 적용 후 사용자의 변환 시작 대기 |
| running 43% | 해당 요청의 인코딩 진행률 |
| cancel_pending | 사용자 확인 대기. 영상 변환은 계속 진행 |
| pendingSave / saving / saveFailed | 저장 대기 / 저장 중 / 저장 실패 후 재시도 가능 |
| applied | 저장 완료 |
| stale / expired / rejected | 대상 또는 설정 변경 / 제한 시간 초과 / 거절 |
| cancelled / failed | 실제 취소 / 변환 실패 |
