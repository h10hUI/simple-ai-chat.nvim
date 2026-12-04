# 実装の進め方

新機能は次の手順で進める。

1. 機能ごとの仕様ファイルを `.claude/docs/` に作る（`.claude/docs/deepseek-provider-spec.md` と同じ形式：目的／変更不要な箇所／設計／実装／決定事項）。
2. ユーザーが「実装して」と言うまで `lua/` や `deno/` は編集しない。仕様の合意が先。
3. 実装後、`.claude/docs/overview.md`・`README.md`・この CLAUDE.md に影響する箇所を更新する。

先回り実装はしないこと。実装と spec にズレが生じたら spec を先に更新する。
