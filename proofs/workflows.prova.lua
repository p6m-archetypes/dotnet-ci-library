--- Proofs for the workflows dotnet-ci-library renders (docs/design/workflows.md).
---
--- Each test reads a render of THIS checkout (archetype.lua renders the library standalone), so a
--- change is checked before the library's `v1` tag moves to every .NET service archetype.

local D = "docs/design/workflows.md#"
local WORKFLOWS = { ".github/workflows/build.yaml", ".github/workflows/promote.yaml" }

local rendered = prova.fixture("dotnet-ci:render", Scope.File, function(ctx)
  return archetect.render{
    source = ".",
    answers = { ["project-name"] = "example-service" },
    defaults = true,
    destination = ctx:tempdir("dotnet-ci-render"),
  }
end)

-- Every step that calls an action, across both workflows: { file, job, uses, with }.
local function steps(root)
  local out = {}
  for _, rel in ipairs(WORKFLOWS) do
    local wf = yaml.decode(fs.read(root .. "/" .. rel))
    for job_name, job in pairs(wf.jobs or {}) do
      for _, step in ipairs(job.steps or {}) do
        if step.uses then
          out[#out + 1] = { file = rel, job = job_name, uses = step.uses, with = step.with or {} }
        end
      end
    end
  end
  table.sort(out, function(a, b) return a.file .. a.job .. a.uses < b.file .. b.job .. b.uses end)
  return out
end

prova.test("renders exactly the build and promote workflows", { covers = { D .. "renders-two-workflows" } },
  function(t)
    local root = t:use(rendered).path
    local files = {}
    for _, p in ipairs(fs.glob(root, "**/*")) do
      -- The glob matches directories too; only a file reads.
      if pcall(fs.read, p) then files[#files + 1] = p:sub(#root + 2) end
    end
    table.sort(files)
    t:expect(files):equals(WORKFLOWS)

    local build = fs.read(root .. "/.github/workflows/build.yaml")
    t:expect(build, "IMAGE_NAME"):contains("IMAGE_NAME: example-service\n")
    t:expect(build, "APPLICATION_NAME"):contains("APPLICATION_NAME: example-service\n")
    -- promote.yaml fills the same two names from project-name. The template-marker loop below
    -- can't catch a broken one, since it skips `{{` for GitHub's `${{`. Each name is matched to the
    -- end of its line, so a suffixed name (example-service-x) doesn't pass as a prefix.
    local promote = fs.read(root .. "/.github/workflows/promote.yaml")
    t:expect(promote, "promote IMAGE_NAME"):contains("IMAGE_NAME: example-service\n")
    t:expect(promote, "promote APPLICATION_NAME"):contains("APPLICATION_NAME: example-service\n")
    for _, rel in ipairs(WORKFLOWS) do
      local text = fs.read(root .. "/" .. rel)
      t:expect(text, rel .. " has no surviving template marker"):never():contains("{%")
      t:expect(text, rel .. " has no surviving raw marker"):never():contains("endraw")
    end
  end)

prova.test("both workflows pass actionlint, shellcheck included", {
  covers = { D .. "actionlint-clean" }, requires = { "docker" },
}, function(t)
  local root = t:use(rendered).path
  -- actionlint 1.7.7 in its own image, which carries shellcheck, pinned to its digest. Paths are
  -- passed explicitly: the render is not a git repository, so actionlint can't discover them.
  -- The image runs as its own `guest` user, and Prova's tempdir is owner-only (0700), so the
  -- container runs as this user instead, or it can't read the render on a Linux runner.
  local id = shell.run({ "id", "-u" }).stdout:gsub("%s+", "") .. ":" .. shell.run({ "id", "-g" }).stdout:gsub("%s+", "")
  local r = shell.run({ "docker", "run", "--rm", "--user", id, "-v", root .. ":/repo", "-w", "/repo",
    "rhysd/actionlint@sha256:887a259a5a534f3c4f36cb02dca341673c6089431057242cdc931e9f133147e9", "-color=false", WORKFLOWS[1], WORKFLOWS[2] })
  t:expect(r.code, r.stdout .. r.stderr):equals(0)
end)

prova.test("every action is pinned to a major-version tag", { covers = { D .. "actions-on-major-tags" } },
  function(t)
    local all = steps(t:use(rendered).path)
    t:expect(#all > 0, "the workflows call actions"):is_true()
    for _, s in ipairs(all) do
      t:expect(s.uses, s.file .. " " .. s.job):matches("^[%w_.-]+/[%w_.-]+@v%d+$")
    end
  end)

prova.test("GitHub's own actions are on their Node 24 majors", { covers = { D .. "node24-majors" } },
  function(t)
    local floor = { ["actions/checkout"] = 5, ["actions/upload-artifact"] = 6, ["actions/download-artifact"] = 7 }
    local seen = {}
    for _, s in ipairs(steps(t:use(rendered).path)) do
      local name, major = s.uses:match("^([^@]+)@v(%d+)$")
      if name and floor[name] then
        seen[name] = true
        t:expect(tonumber(major) >= floor[name], s.uses .. " is at least v" .. floor[name]):is_true()
      end
    end
    for name in pairs(floor) do t:expect(seen[name], name .. " is called"):is_true() end
  end)

-- An action's declared inputs at a tag, read from its action.yml (or action.yaml) on GitHub.
local manifests = {}
local function action_inputs(uses)
  if manifests[uses] then return manifests[uses] end
  local repo, ref = uses:match("^([^@]+)@(.+)$")
  for _, name in ipairs({ "action.yml", "action.yaml" }) do
    local res = http.get("https://raw.githubusercontent.com/" .. repo .. "/" .. ref .. "/" .. name)
    if res.status == 200 then
      manifests[uses] = (yaml.decode(res.body) or {}).inputs or {}
      return manifests[uses]
    end
  end
  error("no action.yml for " .. uses, 0)
end

prova.test("every input passed is one the action declares, and every required one is passed", {
  covers = { D .. "inputs-match-actions" },
}, function(t)
  for _, s in ipairs(steps(t:use(rendered).path)) do
    local declared = action_inputs(s.uses)
    local where = s.file .. " " .. s.job .. " " .. s.uses
    for key in pairs(s.with) do
      t:expect(declared[key] ~= nil, where .. " declares input `" .. key .. "`"):is_true()
    end
    for key, spec in pairs(declared) do
      if type(spec) == "table" and spec.required == true and spec.default == nil then
        t:expect(s.with[key] ~= nil, where .. " is passed required input `" .. key .. "`"):is_true()
      end
    end
  end
end)

-- Runs the rendered manifest step's script as the runner does (bash -eo pipefail), with `docker`
-- stubbed to record its calls and `${{ }}` expressions replaced by fixed values. mapfile and
-- `wait $!` on a process substitution need bash 4.4 or later.
local STUB_DOCKER = [[#!/bin/sh
echo "$*" >> "$CALLS"
[ "$3" = inspect ] && echo '{}'
exit 0
]]

local function manifest_step(t, digests, label)
  local root = t:use(rendered).path
  local wf = yaml.decode(fs.read(root .. "/.github/workflows/build.yaml"))
  local script
  for _, job in pairs(wf.jobs or {}) do
    for _, step in ipairs(job.steps or {}) do
      if step.id == "manifest" then script = step.run end
    end
  end
  t:expect(script, "build.yaml has a step with id `manifest`"):never():is_nil()
  script = script:gsub("%${{[^}]*}}", "x")

  local dir = t:tempdir(label)
  local temp, bin = dir .. "/runner", dir .. "/bin"
  fs.mkdir(temp .. "/digests")
  fs.mkdir(bin)
  fs.write(bin .. "/docker", STUB_DOCKER)
  shell.run({ "chmod", "+x", bin .. "/docker" }, { check = true })
  for i, d in ipairs(digests) do fs.write(temp .. "/digests/digest-" .. i .. ".txt", d .. "\n") end
  fs.write(dir .. "/step.sh", script)
  fs.write(dir .. "/calls", "")
  fs.write(dir .. "/output", "")
  local r = shell.run({ "bash", "--noprofile", "--norc", "-eo", "pipefail", dir .. "/step.sh" }, {
    env = { PATH = bin .. ":" .. os.getenv("PATH"), RUNNER_TEMP = temp, CALLS = dir .. "/calls",
      GITHUB_OUTPUT = dir .. "/output" },
  })
  return r, fs.read(dir .. "/calls")
end

prova.test("the manifest takes every platform digest, and fails without them", {
  covers = { D .. "manifest-needs-every-digest" },
}, function(t)
  local v = shell.run({ "bash", "-c", "echo ${BASH_VERSINFO[0]}${BASH_VERSINFO[1]}" })
  t:expect(tonumber(v.stdout) >= 44, "bash 4.4 or later on PATH (got " .. v.stdout .. ")"):is_true()

  local ok, calls = manifest_step(t, { "sha256:aaa", "sha256:bbb" }, "two")
  t:expect(ok.code, ok.stdout .. ok.stderr):equals(0)
  local repo = "x/x-docker-local/applications/x"
  t:expect(calls):contains("imagetools create -t " .. repo .. ":x " .. repo .. "@sha256:aaa " .. repo .. "@sha256:bbb\n")

  local missing, none = manifest_step(t, {}, "none")
  t:expect(missing.code, "no digest files fails the step"):never():equals(0)
  t:expect(none, "no manifest is created"):never():contains("imagetools create")
end)
