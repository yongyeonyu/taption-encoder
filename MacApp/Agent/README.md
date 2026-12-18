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

앱 밖으로 파일명, 경로, 원본, 사진 식별자, 구입 정보, 별 잔액을 제공하는 도구는 없다. 파일 추가·삭제, 순서 변경, 저장 위치, 구매·복원, 공유·외부 전송, 승인과 취소는 사용자 전용이다. 세션 정보는 앱 재시작 시 사라진다. 상시 서버, WebSocket, 기기 간 동기화, OAuth, 운영 키 발급, iOS 앱의 에이전트 수신은 미지원이다. iOS의 파일 단축어는 별도 기능이다.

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
