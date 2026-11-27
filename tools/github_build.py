"""手动打包辅助：使用 Git Credential Manager 现有凭据，不记录或输出令牌。"""
import argparse
import hashlib
import io
import json
import os
from pathlib import Path
import plistlib
import subprocess
import time
import urllib.error
import urllib.request
import urllib.parse
import zipfile

ROOT = Path(__file__).resolve().parents[1]
REPO = 'shaoqilan/BluOpen'
WORKFLOW = 'ios-package.yml'


def git(*args):
    return subprocess.check_output(['git', *args], cwd=ROOT, text=True, encoding='utf-8').strip()


def credential():
    environment = dict(os.environ, GIT_TERMINAL_PROMPT='0', GCM_INTERACTIVE='never')
    result = subprocess.run(['git', 'credential', 'fill'], input='protocol=https\nhost=github.com\n\n',
                            capture_output=True, text=True, cwd=ROOT, env=environment)
    values = dict(line.split('=', 1) for line in result.stdout.splitlines() if '=' in line)
    token = values.get('password')
    if result.returncode or not token:
        raise RuntimeError('Git Credential Manager 没有可用 GitHub 凭据；请先登录 GitHub')
    return token


TOKEN = None


class ArtifactRedirectHandler(urllib.request.HTTPRedirectHandler):
    """GitHub 产物跳转到签名存储地址时，不向另一主机转发 GitHub 令牌。"""

    def redirect_request(self, request, response, code, message, headers, new_url):
        redirected = super().redirect_request(request, response, code, message, headers, new_url)
        if redirected is not None and urllib.parse.urlparse(request.full_url).hostname != urllib.parse.urlparse(new_url).hostname:
            redirected.remove_header('Authorization')
        return redirected


def api(path, payload=None, raw=False):
    request = urllib.request.Request('https://api.github.com/repos/' + REPO + '/' + path,
        data=None if payload is None else json.dumps(payload).encode(),
        headers={'Authorization': 'Bearer ' + TOKEN, 'Accept': 'application/vnd.github+json',
                 'X-GitHub-Api-Version': '2022-11-28', 'User-Agent': 'BluOpen-build-helper',
                 'Content-Type': 'application/json'})
    opener = urllib.request.build_opener(ArtifactRedirectHandler())
    with opener.open(request, timeout=60) as response:
        content = response.read()
    if raw: return content
    return json.loads(content) if content else {}


def dispatch():
    sha = git('rev-parse', 'HEAD')
    branch = git('branch', '--show-current')
    remote = api('commits/' + branch)
    if remote['sha'] != sha:
        raise RuntimeError('远端分支与本地 HEAD 不一致，请先推送后再打包')
    response = api('actions/workflows/' + WORKFLOW + '/dispatches', {'ref': branch})
    if response.get('workflow_run_id'):
        print(json.dumps(response)); return
    for _ in range(10):
        runs = api('actions/workflows/' + WORKFLOW + '/runs?event=workflow_dispatch&per_page=10')['workflow_runs']
        # 此仓库仅手动打包；匹配本次新提交，避免取到其他提交的产物。
        matches = [r for r in runs if r['head_sha'] == sha]
        if matches:
            run = max(matches, key=lambda r: r['id'])
            print(json.dumps({k: run[k] for k in ('id', 'html_url', 'head_sha', 'status', 'conclusion')})); return
        time.sleep(2)
    raise RuntimeError('触发已发送，但尚未找到运行记录；请检查 Actions，避免重复触发')


def status(run_id):
    run = api(f'actions/runs/{run_id}')
    print(json.dumps({k: run[k] for k in ('id', 'html_url', 'head_sha', 'status', 'conclusion')}))
    jobs = api(f'actions/runs/{run_id}/jobs')['jobs']
    for job in jobs:
        print(json.dumps({'job': job['name'], 'conclusion': job['conclusion'],
                          'steps': [{k: s[k] for k in ('name', 'status', 'conclusion')} for s in job['steps']]}))


def download(run_id, destination):
    run = api(f'actions/runs/{run_id}')
    if run['conclusion'] != 'success': raise RuntimeError('本次打包没有成功，不下载或覆盖旧文件')
    if run['head_sha'] != git('rev-parse', 'HEAD'): raise RuntimeError('本地 HEAD 与构建提交不一致')
    artifacts = api(f'actions/runs/{run_id}/artifacts')['artifacts']
    artifact = next(a for a in artifacts if a['name'] == 'BluOpen-ipa' and not a['expired'])
    archive = zipfile.ZipFile(io.BytesIO(api(f'actions/artifacts/{artifact["id"]}/zip', raw=True)))
    ipa = archive.read('BluOpen.ipa')
    digest = hashlib.sha256(ipa).hexdigest()
    expected = archive.read('BluOpen.ipa.sha256').decode().split()[0]
    if digest != expected: raise RuntimeError('IPA SHA-256 校验失败')
    if run['head_sha'] not in archive.read('BUILD-INFO.txt').decode(): raise RuntimeError('构建信息与运行提交不一致')
    with zipfile.ZipFile(io.BytesIO(ipa)) as payload:
        info = plistlib.loads(payload.read('Payload/BluOpen.app/Info.plist'))
        if info['CFBundleIdentifier'] != 'com.bluopen.ios': raise RuntimeError('IPA Bundle ID 不匹配')
        if not payload.read('Payload/BluOpen.app/BluOpen'): raise RuntimeError('IPA 缺少可执行文件')
    local = ROOT / 'build' / 'BluOpen.ipa'
    local.parent.mkdir(exist_ok=True)
    local.write_bytes(ipa)
    target = Path(destination)
    if not target.parent.is_dir(): raise RuntimeError('输出目录不可访问：' + str(target.parent))
    temporary = target.with_name(target.name + '.part')
    try:
        temporary.write_bytes(ipa)
        if hashlib.sha256(temporary.read_bytes()).hexdigest() != digest:
            raise RuntimeError('网络目录写入校验失败，保留原文件')
        os.replace(temporary, target)
    finally:
        if temporary.exists(): temporary.unlink()
    print(json.dumps({'run': run['html_url'], 'commit': run['head_sha'], 'file': str(target),
                      'bytes': len(ipa), 'sha256': digest}, ensure_ascii=False))


if __name__ == '__main__':
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('action', choices=['dispatch', 'status', 'download'])
    parser.add_argument('--run-id', type=int)
    parser.add_argument('--destination', help='下载交付路径（仅运行时传入，不保存在仓库）')
    args = parser.parse_args()
    if args.action == 'download' and not args.destination:
        parser.error('download requires --destination')
    try:
        TOKEN = credential()
        if args.action == 'dispatch': dispatch()
        elif args.run_id is None: parser.error('--run-id is required')
        elif args.action == 'status': status(args.run_id)
        else: download(args.run_id, args.destination)
    except urllib.error.HTTPError as error:
        raise SystemExit(f'GitHub API HTTP {error.code}，请检查凭据权限和 Actions 设置') from None
    except Exception as error:
        raise SystemExit(str(error)) from None
