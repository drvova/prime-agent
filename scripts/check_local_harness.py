#!/usr/bin/env python3
"""Drive the real kernel through session-local/global memory CRUD and isolation.

Uses the restore-notice check's loopback-provider protocol and subprocess
isolation. Checks actual tool results and persisted files, not source strings.
"""
import argparse
import http.server
import json
import os
from pathlib import Path
import sys
import tempfile
import threading

from check_restore_notice import invoke, texts, Server
from lifecycle_lib import digest, session_transcripts, state_file_text

MARKER = 'LOCAL_HARNESS_PARITY='
READ = """(define (memory-rows state)
  (cond [(assq 'memory (cdr (assq 'entries state))) => cdr] [else '()]))
(define (masked rows id)
  (cond
    [(assq id rows)
     => (lambda (row)
          (append (filter (lambda (field) (not (memq (car field) '(created_at updated_at))))
                          (cdr row))
                  '((created_at . "<timestamp>") (updated_at . "<timestamp>"))))]
    [else 'null]))
(define (sorted-ids rows) (sort string<? (map (lambda (row) (symbol->string (car row))) rows)))
(define local-rows (memory-rows (harness-query view: "state")))
(define global-rows (memory-rows (harness-query view: "state" global: #t)))
(displayln (string-append "LOCAL_HARNESS_PARITY="
                          (value->jsexpr-string (list (cons 'local (masked local-rows 'parity-local))
                                                      (cons 'global (masked global-rows 'parity-global))
                                                      (cons 'deleted (masked local-rows 'parity-delete))
                                                      (cons 'local_ids (sorted-ids local-rows))
                                                      (cons 'global_ids (sorted-ids global-rows))))))"""
SETUP = """(harness-put "memory" "parity-local" "local initial body" title: "local initial")
(harness-put "memory" "parity-local" "local updated body" title: "local updated")
(harness-put "memory" "parity-global" "global initial body" title: "global initial" global: #t)
(harness-put "memory" "parity-global" "global updated body" title: "global updated" global: #t)
(harness-put "memory" "parity-delete" "temporary" title: "delete me")
(unless (harness-delete "memory" "parity-delete") (error "the local delete found nothing"))
(harness-put "memory" "parity-delete-global" "temporary" title: "delete global" global: #t)
(unless (harness-delete "memory" "parity-delete-global" global: #t) (error "the global delete found nothing"))
""" + READ


class Handler(http.server.BaseHTTPRequestHandler):
    def log_message(self, *_args):
        pass

    def do_POST(self):
        if self.path != '/v1/chat/completions':
            self.send_error(404)
            return
        body = json.loads(self.rfile.read(int(self.headers['Content-Length'])))
        requests = self.server.requests[self.server.phase]
        requests.append(body)
        if len(requests) == 1:
            offered = {tool.get('function', {}).get('name') for tool in body.get('tools', [])}
            name = 'eval' if 'eval' in offered else None
            if name is None:
                self.send_error(422, 'No kernel tool offered')
                return
            self.server.tool_names[self.server.phase] = name
            delta = {'tool_calls': [{'index': 0, 'id': 'call_' + self.server.phase,
                     'type': 'function', 'function': {'name': name, 'arguments': json.dumps({
                         'code': SETUP if self.server.phase == 'setup' else READ})}}]}
            finish = 'tool_calls'
        else:
            delta, finish = {'content': 'Fixture complete.'}, 'stop'
        def chunk(delta, reason=None):
            return {'id': 'harness-parity', 'object': 'chat.completion.chunk', 'created': 1,
                    'model': 'harness-fixture', 'choices': [{'index': 0, 'delta': delta,
                                                          'finish_reason': reason}]}
        wire = ''.join('data: ' + json.dumps(item) + '\n\n' for item in (
            chunk({'role': 'assistant', **delta}), chunk({}, finish))) + 'data: [DONE]\n\n'
        self.send_response(200)
        self.send_header('Content-Type', 'text/event-stream')
        self.send_header('Content-Length', str(len(wire.encode())))
        self.end_headers()
        self.wfile.write(wire.encode())


def current_probe(requests, phase):
    """Read only this phase's completed tool call, never historical results."""
    assert requests, 'missing provider requests'
    tool_id = 'call_' + phase
    messages = requests[-1].get('messages', [])
    calls = [call for message in messages if message.get('role') == 'assistant'
             for call in message.get('tool_calls', []) if call.get('id') == tool_id]
    assert len(calls) == 1, 'missing or duplicate current phase tool call ' + tool_id
    results = [message for message in messages if message.get('role') == 'tool'
               and message.get('tool_call_id') == tool_id]
    assert len(results) == 1, 'missing or duplicate current phase tool result ' + tool_id
    probes = [json.loads(line[len(MARKER):]) for text in texts(results[0].get('content'))
              for line in text.splitlines() if line.startswith(MARKER)]
    assert len(probes) == 1, 'missing or duplicate current phase probe ' + tool_id
    return probes[0]


def stored(agent, path):
    state = json.loads(state_file_text(agent, path))
    rows = state['entries']['memory']
    for row in rows.values():
        for key in ('created_at', 'updated_at'):
            row[key] = '<timestamp>'
        # The kernel reads an empty object as '(), which it writes as [].
        for key in ('reference', 'arguments', 'metadata'):
            if row[key] == {}:
                row[key] = []
    return rows


def run_case(binary, root, observation):
    for name in ('home', 'agent', 'sessions', 'work', 'tmp'):
        (root / name).mkdir(parents=True)
    cwd, agent, sessions = root / 'work', root / 'agent', root / 'sessions'
    env = {key: os.environ[key] for key in ('PATH', 'LANG', 'LC_ALL', 'TZ') if key in os.environ}
    env.update(HOME=str(root / 'home'), TMPDIR=str(root / 'tmp'), DO_NOT_TRACK='1',
               PI_OFFLINE='1', PI_CODING_AGENT_DIR=str(agent), PRIME_AGENT_CODING_AGENT_DIR=str(agent),
               PI_SESSION_DIR=str(sessions), PRIME_AGENT_SESSION_DIR=str(sessions),
               XDG_CONFIG_HOME=str(root / 'config'), XDG_CACHE_HOME=str(root / 'cache'),
               XDG_DATA_HOME=str(root / 'data'))
    # Never inject RLM_* harness paths, which would mask missing runtime exports.
    server = Server(root)
    server.RequestHandlerClass = Handler
    server.requests['other'] = []
    thread = threading.Thread(target=server.serve_forever, daemon=True)
    thread.start()
    (agent / 'models.json').write_text(json.dumps({'providers': {'fixture': {
        'api': 'openai-completions', 'apiKey': 'fixture-only',
        'baseUrl': 'http://127.0.0.1:%s/v1' % server.server_address[1],
        'models': [{'id': 'harness-fixture', 'name': 'Harness fixture', 'reasoning': False,
                    'contextWindow': 128000, 'maxTokens': 4096}]}}}))
    (agent / 'settings.json').write_text(json.dumps({'defaultProvider': 'fixture',
        'defaultModel': 'harness-fixture', 'prewarmPythonKernel': False}))
    command = [str(binary), '--mode', 'json', '--provider', 'fixture', '--model',
               'harness-fixture', '--session-dir', str(sessions)]
    try:
        observation['version'] = invoke([str(binary), '--version'], cwd, env)['stdout'].strip()
        probes = {}
        original = None
        for phase in ('setup', 'resume', 'other'):
            server.phase = phase
            args = ['--resume', str(original)] if phase == 'resume' else []
            observation[phase] = invoke(command + args + ['Run the harness parity cell.'], cwd, env)
            observation[phase]['requests'] = server.requests[phase]
            probe = current_probe(server.requests[phase], phase)
            assert len(server.requests[phase]) == 2, 'unexpected provider request sequence'

            saved = dict(session_transcripts(agent, sessions))
            files = list(saved)
            if phase == 'setup':
                assert len(files) == 1, files
                original = files[0]
            current = original if phase != 'other' else next(p for p in files if p != original)
            session_id = json.loads(saved[current].splitlines()[0])['id']
            artifact = root / 'session-artifacts' / session_id
            assert probe['local_ids'] == ([] if phase == 'other' else ['parity-local']), probe
            assert probe['global_ids'] == ['parity-global'], probe
            assert probe['deleted'] is None, probe
            assert (probe['local'] is None) == (phase == 'other'), probe
            if phase != 'other':
                assert stored(agent, artifact / 'harness' / 'harness_state.json') == {'parity-local': probe['local']}
            assert stored(agent, agent / 'harness' / 'harness_state.json') == {'parity-global': probe['global']}
            for scope in ('local', 'global'):
                row = probe[scope]
                if row is not None:
                    assert row['scope'] == scope and row['id'] == 'parity-' + scope, row
                    assert row['title'] == scope + ' updated' and row['content'] == scope + ' updated body', row
            probes[phase] = probe
        assert probes['setup'] == probes['resume'], 'local/global CRUD did not survive resume'
        observation.update(probes=probes, offered_repl_tool_names=server.tool_names)
    finally:
        server.shutdown()
        server.server_close()
        thread.join(timeout=2)


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('--receipt', type=Path, required=True)
    args = parser.parse_args()
    result = {'verified': False,
        'tool_name_selection': 'The offered eval tool.',
        'scope': 'Actual cell results and local/global files: CRUD, resume durability, fresh-session isolation.'}
    try:
        assert sys.platform == 'linux', 'requires Linux hosted CI binaries'
        with tempfile.TemporaryDirectory(prefix='local-harness-check-') as temp:
            binary = Path(os.environ['PA_RUST_BINARY']).resolve()
            observation = result['run'] = {'binary': str(binary), 'binary_sha256': digest(binary)}
            try:
                run_case(binary, Path(temp) / 'rust', observation)
            except Exception as error:
                observation['error'] = str(error)
        assert 'error' not in observation, observation['error']
        result['verified'] = True
    except Exception as error:
        result['error'] = str(error)
    args.receipt.parent.mkdir(parents=True, exist_ok=True)
    args.receipt.write_text(json.dumps(result, indent=2) + '\n')
    print(json.dumps({'receipt': str(args.receipt), 'verified': result['verified'], 'error': result.get('error')}))
    return 0 if result['verified'] else 1


if __name__ == '__main__':
    sys.exit(main())
