# cursortab.smelt

Next-edit suggestions in the [smelt](https://github.com/leonardcser/smelt)
prompt, powered by `cursortab-server` from
[cursortab.nvim](https://github.com/cursortab/cursortab.nvim).

## Requirements

- smelt with `smelt.rpc` and `smelt.prompt.suggest`
- `smelt.history.continuations` for `matching_prompts`
- `cursortab-server` on `PATH`
- a supported completion backend, such as zeta-2.1

## Install

```sh
git clone https://github.com/cursortab/cursortab.smelt ~/.config/smelt/packages/cursortab
```

In `~/.config/smelt/init.lua`:

```lua
require("cursortab").setup({
  provider = {
    type = "zeta-2.1",
    url = "http://localhost:8000",
    model = "zeta-2.1",
    api_key_env = "MY_API_KEY",
  },
})
```

## Usage

- `<Tab>` accepts, `<C-Right>` accepts the next part, `<Esc>` dismisses.
- `/cursortab` shows server status; `/cursortab restart` restarts it.

Inline completions start when you type and stay out of `/` commands, `!`
shell commands and `@file` references.

### Predict the next prompt

To suggest a follow-up in the empty prompt after an assistant reply, add
`predict_next_prompt = true` to your setup. Disable smelt's built-in predictor
so only cursortab offers a suggestion:

```lua
smelt.settings.show_prediction = false
require("cursortab").setup({
  predict_next_prompt = true,
  -- Keep your existing provider settings.
})
```

`<Tab>` inserts the suggestion without sending it. `<Esc>` dismisses it.
Typing switches back to inline completions. Prediction skips cancelled turns,
queued messages and prompts with a draft.

## Options

| Option                | Default              | Description                                         |
| --------------------- | -------------------- | --------------------------------------------------- |
| `cmd`                 | `"cursortab-server"` | Server command                                      |
| `state_dir`           | XDG state dir        | Server log and state directory                      |
| `matching_prompts`    | `0`                  | Past prompts (up to 3) from history sent as context |
| `predict_next_prompt` | `false`              | Suggest a follow-up after an assistant reply        |

`provider`, `behavior`, `log_level` and `contribute_data` go to the server, as
in the Neovim plugin.

## Privacy

For inline completions, your provider receives the prompt, recent edits, up to three
earlier prompts from the session, and the last assistant reply. With
`matching_prompts > 0`, it also receives matching prompts from your history
across all projects.

Next-prompt prediction makes one extra completion request to the same provider,
not a separate chat model. It uses a short excerpt of the last user message
and assistant reply, without matching prompts from history. The role labels
and conversation stay in a temporary document, outside the editable prompt.

`contribute_data = true` shares anonymous metrics, never prompt text, with the
[open dataset](https://github.com/cursortab/api).
