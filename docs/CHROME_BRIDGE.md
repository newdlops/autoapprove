# Chrome에서 Codex 작업 탭 사용하기

AutoApprove의 **연결 설정 → Chrome · Codex → Chrome 확장 설치…**를 누릅니다. 앱이 사용자 계정에 Chrome 연결 도구를 등록하고 Finder에서 ChromeBridge 폴더를 선택합니다.

1. Chrome에서 `chrome://extensions`를 열고 개발자 모드를 켭니다.
2. **압축해제된 확장 프로그램을 로드합니다**를 누르고 Finder에서 선택한 ChromeBridge 폴더를 지정합니다. 폴더는 `~/Library/Application Support/AutoApprove/ChromeBridge`입니다.
3. AutoApprove에서 **연결 확인**을 누릅니다. 기존 Codex 세션에 도구가 보이지 않으면 MCP 서버를 다시 연결합니다.
4. 사용할 사이트에서 **AutoApprove • Codex** 확장 아이콘을 눌러 사이트 접근을 승인합니다. 다시 누르면 권한이 해제됩니다. 허용한 사이트의 로그인 상태는 작업 탭에서도 적용됩니다.
5. Codex에 “desktop_chrome으로 이 주소를 새 작업 그룹에서 열고 내용을 확인해 줘”라고 요청합니다.

확장은 한 번에 한 Chrome 프로필에서 사용합니다. 앱을 옮겼거나 새 버전으로 갱신한 경우 설치 버튼을 다시 누르고 Chrome 확장 관리 페이지에서 새로고침합니다. 사용을 중지하려면 확장을 끄거나 삭제합니다. 수동 제거 시 다른 확장 파일은 그대로 두고 `~/Library/Application Support/Google/Chrome/NativeMessagingHosts/com.autoapprove.codex.json`과 위 ChromeBridge 폴더만 제거합니다.

## 동작 범위

- `desktop_chrome`의 `status`는 연결을 확인합니다. `open`은 허용된 HTTP 또는 HTTPS 주소를 새 비활성 탭에 열며 첫 요청의 `title`을 그룹 이름으로 사용합니다. `list`는 해당 대화에서 만든 작업 탭만 반환합니다.
- `read`는 본문, 링크, 컨트롤을 읽습니다. 긴 본문은 응답의 `nextOffset` 값을 다음 호출의 `offset`으로 사용합니다. `click`과 `fill`은 최상위 페이지의 단일 요소를 CSS 선택자로 지정합니다. 링크는 `open`으로 별도 탭에 엽니다. `close`는 지정한 작업 탭 하나를 닫습니다.
- 작업 탭이 선택돼 있거나 그룹 밖에 있으면 조작하지 않습니다. 사용자가 직접 그룹에 넣은 탭도 제외합니다. Chrome을 다시 시작하거나 확장을 새로고침하면 기존 탭의 제어 권한이 사라집니다.
- 사이트 자체에서 새 창이나 시스템 대화상자를 표시하는 경우까지 포커스를 보장할 수 없습니다. 실제 키 입력, 파일 선택, 비밀번호 입력이나 다른 사이트의 프레임이 필요한 화면은 지원하지 않습니다. 웹페이지 내용은 신뢰할 수 없는 외부 데이터로 취급하세요.

## 검증

macOS에서 `node scripts/chrome-bridge-check.mjs`로 세션과 권한 격리를 확인합니다. `node scripts/chrome-background-live.mjs`는 임시 Chromium 프로필에서 두 탭의 그룹 및 활성 탭 유지를 확인합니다. 릴리스 빌드 후 `node scripts/chrome-native-check.mjs`와 `node scripts/chrome-integration-check.mjs`로 메시지 전달과 실제 확장 연결을 검사합니다.
