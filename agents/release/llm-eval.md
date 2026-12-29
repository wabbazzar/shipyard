## LLM eval

This project has an eval for a feature where a model writes the answer, and
`RUN CONTEXT.config.release.llm_eval_result` is the file it writes. After your
turn the runner reads that file with `kit/evals/eval-result.py check` and records
the outcome under `llmEval`.

- Do not write `llmEval`, and do not call the eval passed or fine anywhere in your
  result. The runner puts its own line first in the report.
- Run the eval only if the project block tells you to, in the foreground, with
  nothing after it that hides its exit code, such as `| tail`.
- Never create, edit or delete the result file yourself.
- A missing, old, broken, unfinished or failed result sets `pass=false`. A skip that
  a person agreed to lets the run pass until its last day, and is shown as a skip.
