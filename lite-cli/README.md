# Lite-CLI

Ruby 표준 라이브러리만 사용해 Ollama와 대화하고 파일/셸 작업을 수행하는 CLI입니다.

## 실행

Ollama를 실행하고 모델을 하나 다운로드한 뒤 시작합니다.

```sh
ollama serve
ollama pull llama3.2
./bin/lite-cli
```

다른 모델을 바로 선택하거나 작업 확인을 생략할 수도 있습니다.

```sh
./bin/lite-cli --model qwen2.5-coder:7b
./bin/lite-cli --yes
```

## 패키지 설치

RubyGems 패키지를 만들어 설치하면 어디서든 `lite-cli` 명령으로 실행할 수 있습니다.

```sh
gem build lite-cli.gemspec
gem install ./lite-cli-0.1.0.gem
lite-cli
```

설치 없이 현재 소스에서 실행하려면 `./bin/lite-cli`를 사용하십시오. 런타임 추가 라이브러리는 필요하지 않습니다.

## 기능

- 대화 내용은 프로젝트의 `data/conversation.json`에 저장됩니다.
- 선택 모델은 `data/config.json`, 시스템 프롬프트는 별도 파일인 `data/prompt.json`에 저장되며 프로그램을 재시작해도 유지됩니다. `/system`으로 현재 값을 확인하고 `/system TEXT`로 변경합니다.
- 데이터 위치를 바꾸려면 `LITE_CLI_DATA=/path/to/data` 환경 변수를 사용합니다.
- `/file PATH`, `/shell COMMAND`로 직접 파일을 읽거나 셸 명령을 실행할 수 있습니다.
- LLM은 native Ollama tool call 또는 JSON fallback으로 `file_read`, `file_write`, `shell_exec`를 호출할 수 있습니다.
- `/model add NAME`, `/model remove NAME`, `/models`로 모델을 관리합니다.
- Ollama 주소는 `OLLAMA_HOST` 환경 변수로 바꿀 수 있습니다.

파일 쓰기와 셸 실행은 기본적으로 확인을 요구합니다. 신뢰하는 작업 환경에서만 `--yes`를 사용하십시오.