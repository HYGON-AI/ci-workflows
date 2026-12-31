# HYGON-AI CI Workflows

HYGON-AI 各仓库共享的 GitHub Actions workflow 仓库。

## 现有 workflow

### Quality Gate

`.github/workflows/quality-gate.yml`

PR 代码质量门禁，调用组织统一的 `HYGON-AI/quality-gate/.github/workflows/pr-quality-gate.yml`。

### Chef Model Test

`.github/workflows/chef-model-test.yml`

可复用 workflow（`on: workflow_call`）：镜像发布成功后，触发私有仓库
`HYGON-AI/inference-chef-das` 的 `external-model-test.yml`，等待 Chef 运行结束，
并把测试报告链接写入调用方 job 的 step summary。

触发和等待逻辑在通用脚本 `.github/scripts/run-external-workflow.sh` 中，workflow
使用 `job.workflow_sha` 检出与自身同版本的脚本。

## 通用脚本

`.github/scripts/run-external-workflow.sh`

触发任意仓库的 `workflow_dispatch` workflow 并等待结束。GitHub 的 dispatch API
不返回 run id，所以脚本会在 dispatch 前记录目标 workflow 的最新
`databaseId`，dispatch 后用 `gh run list` 找到新建的 run（可用
`--match-title` 按 `displayTitle` 匹配），再轮询该 run 的 `conclusion`。

```bash
bash .github/scripts/run-external-workflow.sh \
  --repo OWNER/REPO \
  --workflow workflow.yml \
  --ref main \
  --match-title 'PR 123 .*<source-sha>$' \
  --summary-label '模型测试和报告' \
  --field key=value
```

主要参数：`--repo`、`--workflow`、`--ref`、可重复的 `--field KEY=VALUE`、
`--match-title`（必填，应为每次调用唯一的匹配规则）、`--summary-label`、
`--poll-interval`、`--timeout-seconds`。
成功时在标准输出打印 run URL；设置 `GITHUB_OUTPUT` 时同时写入 `run_id` 和
`run_url`。未设置 `GH_TOKEN` 时使用 gh CLI 当前登录状态。

脚本会在 dispatch 后按 `databaseId` 升序检查 `before_id` 之后的新 run，并要求
匹配 `--match-title` 的候选唯一；如果发现多个候选，会报错退出而不是猜测归属。

## 调用 Chef Model Test

在业务仓库已经完成镜像构建和推送的 workflow 中增加一个 job，固定到
`ci-workflows` 的完整 commit SHA（不要用 `main`）：

```yaml
jobs:
  model-test:
    uses: HYGON-AI/ci-workflows/.github/workflows/chef-model-test.yml@<完整commit SHA>
    with:
      source_repo: ${{ github.repository }}
      source_pr: ${{ github.event.pull_request.number }}
      source_sha: ${{ needs.authorize.outputs.source_sha }}
      image: ${{ needs.publish-image.outputs.image }}
      image_id: ${{ needs.publish-image.outputs.image_id }}
      hardware: all
      models_file: .github/ci/chef-models.json
      models_ref: ${{ github.event.pull_request.base.sha }}
    secrets:
      CHEF_DISPATCH_TOKEN: ${{ secrets.CHEF_DISPATCH_TOKEN }}
```

调用方 job 需要 `needs` 依赖前面的授权和镜像发布 job，或者把需要的值放在
`needs.<job>.outputs` 中传入。

### Inputs

| 输入 | 必填 | 默认值 | 说明 |
| --- | --- | --- | --- |
| `source_repo` | 是 | - | 发起构建的来源仓库，如 `HYGON-AI/flash-attention-das` |
| `source_pr` | 是 | - | 来源 PR 编号 |
| `source_sha` | 是 | - | 经审批的源码 commit 完整 SHA |
| `image` | 是 | - | 已推送到 Harbor 的完整镜像地址 |
| `image_id` | 是 | - | `docker image inspect --format '{{.Id}}'` 得到的 `sha256:...` |
| `hardware` | 否 | `all` | 传给 Chef 的硬件范围：`BW1000`、`BW1100` 或 `all` |
| `models_file` | 否 | 空 | 调用方仓库中的模型配置 JSON 路径，相对于仓库根目录 |
| `models_ref` | 否 | 空 | 读取 `models_file` 的完整 40 位 commit SHA；为空时优先用 PR 的 `base.sha`，否则用 `github.sha` |
| `models` | 否 | 空 | 直接传入的模型配置 JSON 数组字符串；`models_file` 非空时优先使用文件 |

`models_file` 默认从调用方 PR 的 `github.event.pull_request.base.sha` 检出（非 PR
事件回退到 `github.sha`），也可通过 `models_ref` 显式指定受信的完整 commit SHA；
不会读取 PR head 或 PR merge commit。
配置文件应为 JSON 数组，每项包含 `model`、`quantization`，可选 `hardware`、
`cookbook_id`。参考 `flash-attention-das` 的 `.github/ci/chef-models.json`。

### 手动触发（测试）

workflow 同时提供 `workflow_dispatch`，合入 `main` 后可在本仓库 Actions 页面点
**Run workflow**。模型清单由各业务仓库自行维护，本仓库不内置默认清单；直接手动
触发时通过 `models` 传入 JSON 数组，例如从业务仓库读取文件：

```bash
gh workflow run chef-model-test.yml -R HYGON-AI/ci-workflows --ref main \
  -f source_repo=HYGON-AI/flash-attention-das \
  -f source_pr=<PR号> \
  -f source_sha=<完整40位commit SHA> \
  -f image=<完整镜像地址> \
  -f image_id=<sha256:...> \
  -f hardware=all \
  -f "models=$(cat .github/ci/chef-models.json)"
```

直接在本仓库手动触发时，`CHEF_DISPATCH_TOKEN` 需要配置为组织级 secret（选中
`ci-workflows`）或本仓库的 repository secret；若在其他仓库通过 `workflow_call`
调用，仍由调用方通过 `secrets` 传入。真实测试需要传入已经推送到 Harbor、且满足
Chef 外部测试校验规则的镜像和 image id，否则会在 Chef 的 prepare 阶段失败。

### Secrets

| Secret | 必填 | 说明 |
| --- | --- | --- |
| `CHEF_DISPATCH_TOKEN` | 是 | 对私有仓库 `HYGON-AI/inference-chef-das` 有 Actions 读写权限的 fine-grained PAT 或 GitHub App token |

建议配置为组织级 secret，并仅对需要调用 Chef 的仓库开放；不要在公共仓库中保存
其他私有仓库的 token。token 对应的 actor 还需要与 Chef 仓库的
`CHEF_EXTERNAL_ACTOR` 变量一致。`source_repo` 和镜像格式还需满足 Chef 外部测试
workflow 当前的校验规则。

### Outputs

| 输出 | 说明 |
| --- | --- |
| `run_id` | 外部 Chef workflow 的 run id |
| `run_url` | 外部 Chef workflow 的 run URL |

### 报告归档

Chef run 完成后，workflow 会下载私有仓库 run 中的
`external-model-report-*` artifact，并重新上传到当前 workflow run，artifact 名称
为 `chef-model-report-<Chef run_id>`，保留 30 天。即使 Chef 测试失败，只要已经
生成了报告 artifact，也会尝试归档；当前 job 仍然保持失败状态。

私有仓库的 run 链接只有有权限的组织成员能打开。

## 版本与安全

- 调用方应固定到完整的 commit SHA，避免公共 workflow 变更直接影响所有仓库。
- 调用方只应在受审批的受信事件中调用（例如 `pull_request_target` 加标签审批后），
  不要把带有写权限的 secret 传给执行未审批 PR 代码的 job。
- 公共仓库不保存私有仓库凭据；`CHEF_DISPATCH_TOKEN` 由调用方通过 `secrets` 传入。
- 新增通用 workflow 时，在本目录追加 `.github/workflows/<name>.yml`，并在本
  README 增加输入、secret、权限和调用示例。
