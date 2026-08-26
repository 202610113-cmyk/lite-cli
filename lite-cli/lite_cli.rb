#!/usr/bin/env ruby

require "fileutils"
require "json"
require "net/http"
require "optparse"
require "shellwords"
require "timeout"
require "uri"

class LiteCLI
  DEFAULT_SYSTEM_PROMPT = <<~PROMPT
    You are Lite-CLI, a practical coding assistant. Be concise and explain what you changed.
    You can use tools when the user asks you to inspect or change files, or run a command.
    Only use a tool when it is needed. Never invent tool results.

    When a tool is needed but native tool calls are unavailable, return exactly one JSON object and no markdown:
    {"tool":"file_read|file_write|shell_exec","arguments":{...}}
    file_read arguments: {"path":"relative/or/absolute/path"}
    file_write arguments: {"path":"path","content":"complete new content"}
    shell_exec arguments: {"command":"command to run"}
  PROMPT

  TOOLS = [
    {"type" => "function", "function" => {"name" => "file_read", "description" => "Read a UTF-8 text file.", "parameters" => {"type" => "object", "properties" => {"path" => {"type" => "string"}}, "required" => ["path"]}}},
    {"type" => "function", "function" => {"name" => "file_write", "description" => "Replace a UTF-8 text file with complete content.", "parameters" => {"type" => "object", "properties" => {"path" => {"type" => "string"}, "content" => {"type" => "string"}}, "required" => ["path", "content"]}}},
    {"type" => "function", "function" => {"name" => "shell_exec", "description" => "Run a shell command in the current directory.", "parameters" => {"type" => "object", "properties" => {"command" => {"type" => "string"}}, "required" => ["command"]}}}
  ].freeze

  attr_reader :model

  def initialize(options)
    @model = options[:model]
    @confirm = !options[:no_confirm]
    @ollama = URI.parse(ENV.fetch("OLLAMA_HOST", "http://127.0.0.1:11434"))
    @root = File.expand_path(ENV.fetch("LITE_CLI_DATA", File.join(__dir__, "data")))
    FileUtils.mkdir_p(@root)
    @config_path = File.join(@root, "config.json")
    @memory_path = File.join(@root, "conversation.json")
    @prompt_path = File.join(@root, "prompt.json")
    @config = load_json(@config_path, {"model" => nil})
    @prompt = load_json(@prompt_path, {"system_prompt" => DEFAULT_SYSTEM_PROMPT})
    @model ||= @config["model"] || available_models.first
    raise "Ollama 모델이 없습니다. `ollama pull llama3.2` 후 다시 실행하세요." if @model.to_s.empty?
    @messages = load_json(@memory_path, [])
  end

  def run
    puts "Lite-CLI | model: #{@model} | /help for commands"
    loop do
      print "\n사용자> "
      input = STDIN.gets
      break unless input
      input = input.strip
      next if input.empty?
      break if input == "/exit" || input == "/quit"
      handle_command(input) || chat(input)
    rescue StandardError => e
      warn "오류: #{e.message}"
    end
    puts ""
  end

  private

  def handle_command(input)
    return false unless input.start_with?("/")
    command, argument = input.split(" ", 2)
    case command
    when "/help"
      puts <<~HELP
        /help                 명령어 보기
        /models               Ollama 모델 목록
        /model NAME           사용할 모델 변경
        /model add NAME       모델 다운로드
        /model remove NAME    모델 삭제
        /system TEXT          시스템 프롬프트 설정
        /system               현재 시스템 프롬프트 보기
        /memory               저장된 대화 메시지 수와 크기 보기
        /clear                현재 대화 메모리 삭제
        /file PATH            파일 직접 읽기
        /shell COMMAND        셸 명령 직접 실행
        /exit                 종료
      HELP
    when "/models"
      puts available_models.map { |name| "- #{name}" }
    when "/model"
      manage_model(argument)
    when "/system"
      if argument.to_s.empty?
        puts "현재 시스템 프롬프트:\n#{@prompt["system_prompt"]}"
      else
        @prompt["system_prompt"] = argument
        save_json(@prompt_path, @prompt)
        puts "시스템 프롬프트를 저장했습니다. 다음 실행부터도 유지됩니다."
      end
    when "/memory"
      puts "#{@messages.length} messages, #{JSON.generate(@messages).bytesize} bytes"
    when "/clear"
      @messages = []
      save_json(@memory_path, @messages)
      puts "대화 메모리를 삭제했습니다."
    when "/file"
      puts read_file(argument)
    when "/shell"
      puts execute_shell(argument, true)
    else
      puts "알 수 없는 명령입니다. /help를 확인하세요."
    end
    true
  end

  def chat(input)
    @messages << {"role" => "user", "content" => input}
    4.times do
      print "\nLLM> 응답 생성 중..."
      $stdout.flush
      response = ollama_chat
      message = response.fetch("message")
      tool_calls = message["tool_calls"] || []
      if tool_calls.empty?
        content = message["content"].to_s
        content = message["thinking"].to_s if content.empty?
        fallback = parse_fallback_tool(content)
        if fallback
          @messages << {"role" => "assistant", "content" => content}
          result = execute_tool(fallback["tool"], fallback["arguments"] || {})
          @messages << {"role" => "tool", "content" => result}
          next
        end
        @messages << {"role" => "assistant", "content" => content}
        puts "\nLLM> #{content.empty? ? "(빈 응답)" : content}"
        persist_memory
        return
      end

      @messages << message
      tool_calls.each do |call|
        function = call.fetch("function")
        arguments = function["arguments"]
        arguments = JSON.parse(arguments) if arguments.is_a?(String)
        result = execute_tool(function.fetch("name"), arguments)
        @messages << {"role" => "tool", "content" => result, "name" => function["name"]}
      end
    end
    raise "도구 호출이 너무 많습니다."
  ensure
    persist_memory if @messages
  end

  def ollama_chat
    messages = [{"role" => "system", "content" => @prompt["system_prompt"]}] + @messages
    body = {"model" => @model, "messages" => messages, "stream" => false}
    body["tools"] = TOOLS unless @tools_supported == false
    request("/api/chat", body: body)
  rescue RuntimeError => e
    raise unless @tools_supported != false && e.message.include?("does not support tools")
    @tools_supported = false
    retry
  end

  def execute_tool(name, arguments)
    case name
    when "file_read"
      read_file(arguments.fetch("path"))
    when "file_write"
      write_file(arguments.fetch("path"), arguments.fetch("content"))
    when "shell_exec"
      execute_shell(arguments.fetch("command"), @confirm)
    else
      "tool error: unknown tool #{name}"
    end
  rescue StandardError => e
    "tool error: #{e.message}"
  end

  def read_file(path)
    File.read(path.to_s, encoding: "UTF-8")
  end

  def write_file(path, content)
    path = File.expand_path(path.to_s)
    approve?("파일을 덮어쓸까요? #{path}")
    FileUtils.mkdir_p(File.dirname(path))
    File.write(path, content.to_s, mode: "w", encoding: "UTF-8")
    "file written: #{path}"
  end

  def execute_shell(command, confirm)
    raise "셸 명령을 입력하세요." if command.to_s.strip.empty?
    approve?("셸 명령을 실행할까요? #{command}") if confirm
    output = `#{command} 2>&1`
    "exit=#{Process.last_status.exitstatus}\n#{output}"
  end

  def approve?(question)
    return true unless @confirm
    print "#{question} [y/N] "
    raise "사용자가 취소했습니다." unless STDIN.gets.to_s.strip.downcase == "y"
    true
  end

  def manage_model(argument)
    action, name = argument.to_s.split(" ", 2)
    case action
    when "add"
      raise "모델 이름을 입력하세요." if name.to_s.empty?
      request("/api/pull", body: {"name" => name, "stream" => false})
      @model = name
      @config["model"] = name
      save_json(@config_path, @config)
      puts "모델을 추가하고 선택했습니다: #{name}"
    when "remove"
      raise "모델 이름을 입력하세요." if name.to_s.empty?
      request("/api/delete", body: {"name" => name}, method: Net::HTTP::Delete)
      puts "모델을 삭제했습니다: #{name}"
    else
      @model = action
      @config["model"] = @model
      save_json(@config_path, @config)
      puts "사용 모델: #{@model}"
    end
  end

  def available_models
    request("/api/tags", method: Net::HTTP::Get)["models"].to_a.map { |item| item["name"] }
  end

  def request(path, body: nil, method: Net::HTTP::Post)
    http = Net::HTTP.new(@ollama.host, @ollama.port)
    http.use_ssl = @ollama.scheme == "https"
    http.open_timeout = 10
    http.read_timeout = 600
    http.write_timeout = 600
    request = method.new(path)
    request["Content-Type"] = "application/json"
    request.body = JSON.generate(body) if body
    response = http.request(request)
    raise "Ollama HTTP #{response.code}: #{response.body}" unless response.is_a?(Net::HTTPSuccess)
    response.body.empty? ? {} : JSON.parse(response.body)
  end

  def parse_fallback_tool(content)
    match = content.to_s.match(/\{\s*"tool"\s*:.*\}/m)
    JSON.parse(match[0]) if match
  rescue JSON::ParserError
    nil
  end

  def persist_memory
    save_json(@memory_path, @messages)
  end

  def load_json(path, default)
    JSON.parse(File.read(path, encoding: "UTF-8"))
  rescue Errno::ENOENT, JSON::ParserError
    default
  end

  def save_json(path, value)
    temp = "#{path}.tmp"
    File.write(temp, JSON.pretty_generate(value), encoding: "UTF-8")
    File.rename(temp, path)
  end
end

options = {model: nil, no_confirm: false}
OptionParser.new do |parser|
  parser.banner = "Usage: ruby lite_cli.rb [options]"
  parser.on("-m", "--model MODEL", "Ollama model") { |value| options[:model] = value }
  parser.on("-y", "--yes", "Skip file and shell confirmations") { options[:no_confirm] = true }
  parser.on("-h", "--help", "Show help") { puts parser; exit }
end.parse!

LiteCLI.new(options).run