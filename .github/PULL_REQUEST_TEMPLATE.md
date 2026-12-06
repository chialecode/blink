Closes #

## 做了什么

<!-- 行为变化、关联需求 FR/NFR 与验收场景 AC；没有行为变化的文档/维护工作直接说明。 -->

## 验证

<!-- 实际命令、结果与证据路径；没运行的写 not-run 和原因；正文统一使用普通列表 `- `，不使用 `- [ ]` 任务清单（CI 状态由 GitHub Checks 原生跟踪）。 -->

- 通过：`python -B scripts/check.py --quick`
- not-run：<项与原因，无则删>

## 风险

<!-- 接口、数据、权限、兼容与恢复的变化；是否碰了高风险清单（docs/dev-rules/workflow.md#high-risk），碰了就加 risk:high 标签。 -->

风险等级：低风险 / 高风险（选一，删掉另一项；高风险需加 `risk:high` 标签，完成审核前本机 dev 安装并等用户测试后合并）

每个提交都带 `Signed-off-by`（`git commit -s`）。
