program local_models_tests;
(*
  Local models (docs/local-models.md): everything around the engine that is
  not llama.cpp itself, which is all Free Pascal can build of it.

    - the catalog: keys and files unique, every repository and path valid,
      tiers and sizes sane, no model said to use tools, the ones not
      load-tested saying so;
    - chat formats: the model's own template unless a named one is set,
      the file-name guess the engine falls back on, an unknown setting
      ignored;
    - Hugging Face: repository and path rules (no "..", no other host),
      URLs, shards split and listed, model ids, the search and file-list
      answers, hashes, a sharded model offered once;
    - the DLL folder: a PE header's machine, imports and exports, what is
      missing and who needs it, a folder without a CPU backend plugin, an
      older llama.dll told by its exports, 32-bit DLLs refused, the search
      order;
    - memory: need grows with the file and the window, the three verdicts;
    - the conversation cut to the window, the reply budget, speeds;
    - the relay envelope in and out, SSE frames across chunk boundaries,
      the backoff;
    - the gateway's config switched to the local model and back;
    - SHA-256 against the standard vectors, across block boundaries;
    - the host with the echo engine: load, run, cancel, benchmark, unload,
      a failed load, a run with no model;
    - the models folder: listing, a sharded model as one entry, .part
      files, deleting, names that are paths refused;
    - with PASCLAW_TEST_HUB set (make test-local-models starts a fake
      hub): a download, its hash checked, a stopped one continued with a
      Range request, a wrong hash thrown away, a missing file, a search.
*)
{$IFDEF FPC}{$MODE DELPHI}{$ENDIF}
{$H+}

uses
  {$IFDEF FPC}{$IFDEF UNIX}
  cthreads,
  {$ENDIF}{$ENDIF}
  SysUtils, Classes,
  PasClaw.JSON,
  PasClaw.Client.LocalModel,
  PasClaw.Client.LocalModel.LlamaApi,
  PasClaw.Client.LocalModel.Host,
  PasClaw.Client.LocalModel.Files;

var
  Failures: Integer = 0;

procedure Check(Cond: Boolean; const Name: string);
begin
  if not Cond then
  begin
    Inc(Failures);
    WriteLn('FAIL: ', Name);
  end;
end;

procedure CheckEq(const Got, Want, Name: string); overload;
begin
  if Got <> Want then
  begin
    Inc(Failures);
    WriteLn('FAIL: ', Name, sLineBreak, '  got:  ', Got, sLineBreak, '  want: ', Want);
  end;
end;

procedure CheckEq(Got, Want: Int64; const Name: string); overload;
begin
  if Got <> Want then
  begin
    Inc(Failures);
    WriteLn('FAIL: ', Name, ': got ', Got, ', want ', Want);
  end;
end;

type
  { Counts a token for each four characters, as the estimate does, so the
    numbers in the fitting tests can be worked out by hand. }
  TCounter = class
    function Count(const Text: string): Integer;
  end;

function TCounter.Count(const Text: string): Integer;
begin
  Result := (Length(Text) + 3) div 4;
  if Result < 1 then Result := 1;
end;

{ ---- catalog ---- }

procedure TestRecommend;
(* The model suggested for a machine, from its memory alone. *)
const
  GBS: array[0..15] of Integer = (0, 1, 2, 3, 4, 5, 6, 7, 8, 9, 10, 12, 16, 32, 64, 512);
  KEYS: array[0..15] of string = ('smollm135', 'smollm135', 'smollm135',
    'qwen3.5-0.8b', 'llama1b', 'qwen3.5-2b', 'gemma4e2b', 'qwen3.5-4b', 'qwen3.5-4b',
    'qwen3.5-4b', 'qwen3.5-9b', 'qwen3.5-9b', 'qwen3.5-9b', 'qwen3.5-9b', 'qwen3.5-9b',
    'qwen3.5-9b');
var
  I, J: Integer;
  It, Sm: TLocalCatalogItem;
  GB: Int64;
begin
  GB := Int64(1) shl 30;
  for I := 0 to High(GBS) do
    CheckEq(LocalCatalogRecommend(GBS[I] * GB), KEYS[I],
      IntToStr(GBS[I]) + ' GB of memory');
  CheckEq(LocalCatalogRecommend(-5), 'smollm135', 'nonsense memory: the smallest');
  { a machine sold as 16 GB reports a little less }
  Check(LocalRamGB(Round(15.9 * GB)) = 16, '15.9 GB is 16');
  Check(LocalRamGB(Round(5.4 * GB)) = 5, '5.4 GB is 5');
  CheckEq(LocalCatalogRecommend(Round(5.4 * GB)), 'qwen3.5-2b', '5.4 GB');
  CheckEq(LocalCatalogRecommend(Round(5.6 * GB)), 'gemma4e2b', '5.6 GB');
  { whatever it picks is in the catalog, general, loadable by the released
    DLLs, and fits with room to spare -- or is the smallest there is }
  Sm := LocalCatalogItem(0);
  for J := 1 to LocalCatalogCount - 1 do
    if LocalCatalogItem(J).SizeMB < Sm.SizeMB then Sm := LocalCatalogItem(J);
  for I := 0 to 300 do
  begin
    Check(LocalCatalogFind(LocalCatalogRecommend(I * GB), It), 'a catalog entry at ' + IntToStr(I));
    if It.Key <> Sm.Key then
    begin
      Check(LocalCatalogGeneral(It), It.Key + ' is general chat');
      Check(It.Tested, It.Key + ' was load-tested');
      Check(It.MinRamGB + 2 <= I, It.Key + ' leaves room at ' + IntToStr(I) + ' GB');
      Check(LocalCatalogFits(It, I * GB), It.Key + ' fits');
    end;
  end;
  { between two that need the same memory: the one trained for tools, then
    the one earlier in the catalog, where the current families come first }
  Check(LocalCatalogFind('qwen3.5-4b', It) and LocalCatalogFind('gemma4e4b', Sm) and
    (It.MinRamGB = Sm.MinRamGB), 'Qwen 3.5 4B and Gemma 4 E4B need the same');
  Check(LocalCatalogFind('gemma26b', It) and not LocalCatalogGeneral(It),
    'a model that was not load-tested is never the suggestion');
  Check(LocalCatalogFind('qwencoder', It) and not LocalCatalogGeneral(It), 'the coder is not general');
  Check(LocalCatalogFind('gemmasutra', It) and not LocalCatalogGeneral(It), 'nor the fine-tune');
  Check(LocalCatalogFind('glm47', It) and not LocalCatalogFits(It, 16 * GB), 'a server model does not fit 16 GB');
  Check(LocalCatalogFits(It, 0), 'unknown memory rules nothing out');
  Check(LocalCatalogFind('qwen3b', It) and LocalCatalogFits(It, 4 * GB) and
    not LocalCatalogFits(It, 3 * GB), 'fits is MinRamGB against the machine');
end;

procedure TestCatalog;
var
  I, J: Integer;
  A, B, Found: TLocalCatalogItem;
  Parts: TLocalStrings;
  Low, High_, Server: Integer;
begin
  Check(LocalCatalogCount >= 27, 'the catalog has localpal''s models and the current small ones');
  { the families the engine was moved to llama.cpp b11985 for: each has an
    entry that was loaded and answered (docs/local-models.md has the table) }
  Check(LocalCatalogFind('qwen3.5-0.8b', Found) and Found.Tested and (Found.Tier = ltLowEnd), 'Qwen 3.5 0.8B, tested');
  Check(LocalCatalogFind('gemma4e2b', Found) and Found.Tested, 'Gemma 4 E2B, tested');
  Check(LocalCatalogFind('lfm2.6b', Found) and Found.Tested, 'LFM2.5 2.6B, tested');
  Check(LocalCatalogFind('k2horizon', Found) and Found.Tested, 'K2-Horizon, tested');
  Check(LocalCatalogFind('Qwen3.5-9B-Q4_K_M.gguf', Found) and (Found.Key = 'qwen3.5-9b'), 'Qwen 3.5 9B by file name');
  Low := 0;
  High_ := 0;
  Server := 0;
  for I := 0 to LocalCatalogCount - 1 do
  begin
    A := LocalCatalogItem(I);
    Check(ValidRepoId(A.RepoId), A.Key + ': repository id');
    Check(ValidRepoPath(A.FileName), A.Key + ': file path');
    Check((Pos('Not load-tested', LocalCatalogBadges(A)) > 0) = not A.Tested,
      A.Key + ': the badge says whether it was load-tested');
    Check((A.SizeMB > 50) and (A.MinRamGB >= 1), A.Key + ': size and memory');
    Check(Int64(A.MinRamGB) * 1024 >= A.SizeMB, A.Key + ': needs at least its own size');
    Check(Pos('Chat only', LocalCatalogBadges(A)) = 1, A.Key + ': said to be chat only');
    Check(Length(A.Description) > 10, A.Key + ': described');
    Parts := ShardPaths(A.FileName);
    Check(Length(Parts) >= 1, A.Key + ': parts');
    case A.Tier of
      ltLowEnd: Inc(Low);
      ltHighEnd: Inc(High_);
    else
      Inc(Server);
    end;
    if A.Tier = ltLowEnd then Check(A.MinRamGB <= 9, A.Key + ': small tier is under 10 GB');
    if A.Tier = ltHighEnd then Check(A.MinRamGB >= 24, A.Key + ': large tier is 24 GB+');
    if A.Tier = ltServer then Check(A.MinRamGB >= 64, A.Key + ': server tier is 64 GB+');
    for J := I + 1 to LocalCatalogCount - 1 do
    begin
      B := LocalCatalogItem(J);
      Check(not SameText(A.Key, B.Key), 'keys differ: ' + A.Key);
      Check(not SameText(LocalFileNameOf(A.FileName), LocalFileNameOf(B.FileName)),
        'files differ: ' + A.FileName);
    end;
    Check(LocalCatalogFind(A.Key, Found) and (Found.Key = A.Key), A.Key + ': found by key');
    Check(LocalCatalogFind(LocalFileNameOf(A.FileName), Found) and (Found.Key = A.Key),
      A.Key + ': found by file name');
    Check(LocalCatalogFind(LocalModelId(A.FileName), Found) and (Found.Key = A.Key),
      A.Key + ': found by model id');
  end;
  Check((Low >= 9) and (High_ >= 5) and (Server >= 3), 'three tiers');
  Check(not LocalCatalogFind('', Found), 'empty selector finds nothing');
  Check(not LocalCatalogFind('nope', Found), 'unknown selector finds nothing');
  Check(LocalCatalogFind('SMOLLM360', Found), 'keys ignore case');
  Check(LocalCatalogFind('qwen122b', Found) and (Length(ShardPaths(Found.FileName)) = 3),
    'the 122B model has three parts');
  Check(LocalCatalogFind('smollm135', Found), 'the smallest model is there');
  CheckEq(LocalCatalogSizeLine(Found), '101 MB download, needs about 1 GB of memory', 'size line');
  Check(LocalCatalogFind('gptoss', Found) and not Found.Tested, 'gpt-oss was not load-tested');
  Check(Pos('Not load-tested with llama.cpp ' + LOCAL_DLL_LLAMA_BUILD, LocalCatalogBadges(Found)) > 0,
    'and its badge names the build');
  Check(Pos('may not load', LocalCatalogBadges(Found)) = 0, 'nothing is said to be too new any more');
  Check(LocalTierTitle(ltLowEnd) <> LocalTierTitle(ltHighEnd), 'tier titles');
end;

{ ---- chat formats ---- }

procedure TestChatFormats;
var
  Src: string;
  I: Integer;
begin
  { what the engine falls back on for a file with no usable template: the
    names are llama.cpp's own }
  CheckEq(GuessChatFormat('Qwen2.5-3B-Instruct-Q4_K_M.gguf'), 'chatml', 'qwen is chatml');
  CheckEq(GuessChatFormat('Llama-3.2-1B-Instruct-Q4_K_M.gguf'), 'llama3', 'llama3');
  CheckEq(GuessChatFormat('llama-2-7b-chat.Q4_K_M.gguf'), 'llama2', 'llama2');
  CheckEq(GuessChatFormat('gemma-2-2b-it-Q4_K_M.gguf'), 'gemma', 'gemma');
  CheckEq(GuessChatFormat('gemma-4-E2B-it-Q4_K_M.gguf'), 'gemma4', 'gemma 4 before gemma');
  CheckEq(GuessChatFormat('Gemmasutra-Mini-2B-v1-Q4_K_M.gguf'), 'gemma', 'gemmasutra is gemma');
  CheckEq(GuessChatFormat('SmolLM2-360M-Instruct-Q4_K_M.gguf'), 'chatml', 'smol is chatml');
  CheckEq(GuessChatFormat('Phi-3.5-mini-instruct-Q4_K_M.gguf'), 'phi3', 'phi is phi3');
  CheckEq(GuessChatFormat('phi-4-mini-Q4.gguf'), 'phi4', 'phi 4 before phi');
  CheckEq(GuessChatFormat('tinyllama-1.1b-chat-v1.0.Q4_K_M.gguf'), 'zephyr', 'tinyllama is zephyr');
  CheckEq(GuessChatFormat('mistral-7b-instruct-v0.2.Q4_K_M.gguf'), 'mistral-v1', 'mistral');
  CheckEq(GuessChatFormat('mixtral-8x7b.gguf'), 'mistral-v1', 'mixtral');
  CheckEq(GuessChatFormat('vicuna-13b.gguf'), 'vicuna', 'vicuna');
  CheckEq(GuessChatFormat('gpt-oss-120b-F16.gguf'), 'gpt-oss', 'gpt-oss');
  CheckEq(GuessChatFormat('sub/dir/GLM-4.7-UD-Q4_K_XL-00001-of-00005.gguf'), 'chatglm4', 'glm, with a folder');
  CheckEq(GuessChatFormat('mystery.gguf'), '', 'unknown name: no guess');
  { the folder must not decide: a qwen folder holding another model }
  CheckEq(GuessChatFormat('qwen/mystery.gguf'), '', 'the folder is not the name');
  { every guess is a format that can be named }
  Check(LocalChatFormatKnown(GuessChatFormat('x-llama-3.gguf')) and
    LocalChatFormatKnown(GuessChatFormat('x-gemma-4.gguf')) and
    LocalChatFormatKnown(GuessChatFormat('x-glm.gguf')) and
    LocalChatFormatKnown(GuessChatFormat('x-deepseek.gguf')) and
    LocalChatFormatKnown(GuessChatFormat('x-mistral.gguf')), 'the guesses are named formats');

  CheckEq(ResolveChatFormat('', Src), LOCAL_FORMAT_AUTO, 'no setting: the model''s own template');
  CheckEq(Src, 'model', 'its source');
  CheckEq(ResolveChatFormat('Llama3', Src), 'llama3', 'the setting wins, any case');
  CheckEq(Src, 'setting', 'setting source');
  CheckEq(ResolveChatFormat('jinja', Src), LOCAL_FORMAT_AUTO, 'an unknown setting is ignored');
  CheckEq(Src, 'model', 'and the model''s own is used');
  CheckEq(ResolveChatFormat(LOCAL_FORMAT_AUTO, Src), LOCAL_FORMAT_AUTO, 'auto is not a named format');
  Check(LocalChatFormatCount >= 50, 'the named formats');
  for I := 0 to LocalChatFormatCount - 1 do
    Check(LocalChatFormatKnown(LocalChatFormatName(I)), 'known: ' + LocalChatFormatName(I));
  CheckEq(LocalChatFormatName(0), 'chatml', 'chatml is offered first');
  Check(LocalChatFormatKnown('gemma4') and LocalChatFormatKnown('gpt-oss'), 'gemma4 and gpt-oss can be named');
  Check(not LocalChatFormatKnown(''), 'empty is not a format');
  Check(not LocalChatFormatKnown('chat-ml'), 'near miss is not a format');
  Check(not LocalChatFormatKnown('llama-3'), 'the old bindings'' names are gone');
end;

{ ---- Hugging Face ---- }

procedure TestHub;
const
  HUB = 'https://huggingface.co';
var
  Dir, Prefix: string;
  Index, Total, Width: Integer;
  P: TLocalStrings;
  Repos: TLocalHubRepos;
  Files: TLocalHubFiles;
  Parts: TLocalHubParts;
  JSON: string;
begin
  Check(ValidRepoId('bartowski/SmolLM2-360M-Instruct-GGUF'), 'repo');
  Check(ValidRepoId('a/b.c_d-e'), 'repo with dots');
  Check(not ValidRepoId('nouser'), 'repo needs an owner');
  Check(not ValidRepoId('a/b/c'), 'repo has one slash');
  Check(not ValidRepoId('../x'), 'repo: no dot-dot');
  Check(not ValidRepoId('a/..'), 'repo: no dot-dot name');
  Check(not ValidRepoId('a b/c'), 'repo: no spaces');
  Check(not ValidRepoId('a/b?x=1'), 'repo: no query');
  Check(not ValidRepoId('evil.com/x@huggingface.co/a'), 'repo: no at sign');
  Check(ValidRepoPath('model.gguf'), 'path');
  Check(ValidRepoPath('UD-Q4_K_XL/model-00001-of-00003.gguf'), 'path with a folder');
  Check(not ValidRepoPath('model.bin'), 'path must be .gguf');
  Check(not ValidRepoPath('../model.gguf'), 'path: no dot-dot');
  Check(not ValidRepoPath('a/../model.gguf'), 'path: no dot-dot inside');
  Check(not ValidRepoPath('/model.gguf'), 'path: not absolute');
  Check(not ValidRepoPath('a\model.gguf'), 'path: no backslash');
  Check(not ValidRepoPath('a//model.gguf'), 'path: no empty part');
  Check(not ValidRepoPath('model.gguf?download=1.gguf'), 'path: no query');
  Check(not ValidRepoPath('c:model.gguf'), 'path: no drive');

  CheckEq(HubResolveURL(HUB, 'bartowski/X-GGUF', 'X-Q4_K_M.gguf'),
    'https://huggingface.co/bartowski/X-GGUF/resolve/main/X-Q4_K_M.gguf', 'resolve url');
  CheckEq(HubResolveURL(HUB + '/', 'u/r', 'Q4/my model.gguf'),
    'https://huggingface.co/u/r/resolve/main/Q4/my%20model.gguf', 'resolve url: folder kept, space escaped');
  CheckEq(HubResolveURL(HUB, 'bad', 'x.gguf'), '', 'no url for a bad repo');
  CheckEq(HubResolveURL(HUB, 'u/r', '../x.gguf'), '', 'no url for a bad path');
  CheckEq(HubModelInfoURL(HUB, 'u/r'), 'https://huggingface.co/api/models/u/r?blobs=true', 'info url');
  CheckEq(HubSearchURL(HUB, 'qwen 2.5 & more', 8),
    'https://huggingface.co/api/models?search=qwen%202.5%20%26%20more&filter=gguf&sort=downloads&direction=-1&limit=8',
    'search url');
  Check(Pos('limit=50', HubSearchURL(HUB, 'x', 9999)) > 0, 'search limit capped');
  Check(IsHubURL(HUB, 'https://huggingface.co/u/r/resolve/main/x.gguf'), 'hub url');
  Check(not IsHubURL(HUB, 'https://huggingface.co.evil.com/u/r'), 'not the hub: longer host');
  Check(not IsHubURL(HUB, 'http://huggingface.co/u/r'), 'not the hub: http');
  Check(not IsHubURL(HUB, 'https://evil.com/huggingface.co/u/r'), 'not the hub: other host');
  Check(not IsHubURL(HUB, 'https://huggingface.co'), 'not the hub: no path');
  Check(not IsHubURL(HUB, 'https://huggingface.co/x@evil.com/'), 'not the hub: at sign');

  Check(SplitShardName('UD-Q4_K_XL/GLM-4.7-UD-Q4_K_XL-00001-of-00005.gguf', Dir, Prefix,
    Index, Total, Width), 'shard recognised');
  CheckEq(Dir, 'UD-Q4_K_XL/', 'shard dir');
  CheckEq(Prefix, 'GLM-4.7-UD-Q4_K_XL-', 'shard prefix');
  CheckEq(Index, 1, 'shard index');
  CheckEq(Total, 5, 'shard total');
  CheckEq(Width, 5, 'shard width');
  Check(not SplitShardName('model-Q4_K_M.gguf', Dir, Prefix, Index, Total, Width), 'not a shard');
  Check(not SplitShardName('model-00003-of-00002.gguf', Dir, Prefix, Index, Total, Width),
    'index past the total is not a shard');
  Check(not SplitShardName('model-00000-of-00002.gguf', Dir, Prefix, Index, Total, Width),
    'index zero is not a shard');
  Check(not SplitShardName('model-a-of-b.gguf', Dir, Prefix, Index, Total, Width), 'letters are not a shard');
  Check(not SplitShardName('00001-of-00002.gguf', Dir, Prefix, Index, Total, Width), 'needs a name before');
  P := ShardPaths('UD/m-00002-of-00003.gguf');
  CheckEq(Length(P), 3, 'three parts');
  CheckEq(P[0], 'UD/m-00001-of-00003.gguf', 'part 1 keeps the folder');
  CheckEq(P[2], 'UD/m-00003-of-00003.gguf', 'part 3');
  P := ShardPaths('single.gguf');
  Check((Length(P) = 1) and (P[0] = 'single.gguf'), 'a single file is its own part');
  P := ShardPaths('m-00003-of-00012.gguf');
  Check((Length(P) = 12) and (P[11] = 'm-00012-of-00012.gguf') and (P[0] = 'm-00001-of-00012.gguf'),
    'twelve parts, numbers padded as the name has them');
  CheckEq(LocalFileNameOf('UD-Q4/x.gguf'), 'x.gguf', 'stored flat');
  CheckEq(LocalFileNameOf('C:\models\x.gguf'), 'x.gguf', 'backslash too');
  CheckEq(LocalModelId('SmolLM2-360M-Instruct-Q4_K_M.gguf'), 'smollm2-360m-instruct-q4_k_m', 'model id');
  CheckEq(LocalModelId('C:\m\GLM-4.7-UD-Q4_K_XL-00001-of-00005.gguf'), 'glm-4.7-ud-q4_k_xl',
    'model id of a sharded model');
  CheckEq(LocalModelId('My Model, v2.gguf'), 'my-model--v2', 'no spaces or commas in an id');
  CheckEq(LocalModelId('.gguf'), 'local-model', 'never empty');

  Repos := ParseHubSearch('[{"id":"a/b-GGUF","downloads":1200,"likes":7,"gated":false},' +
    '{"id":"bad id","downloads":1},{"id":"c/d","downloads":5,"gated":"manual"},{"nope":1}]');
  CheckEq(Length(Repos), 2, 'search: valid repositories only');
  CheckEq(Repos[0].Id, 'a/b-GGUF', 'search id');
  CheckEq(Repos[0].Downloads, 1200, 'search downloads');
  Check(not Repos[0].Gated and Repos[1].Gated, 'search: gated');
  CheckEq(Length(ParseHubSearch('{"error":"x"}')), 0, 'search: not a list');
  CheckEq(Length(ParseHubSearch('garbage')), 0, 'search: not JSON');

  JSON := '{"id":"u/r","gated":false,"siblings":[' +
    '{"rfilename":"README.md","size":100},' +
    '{"rfilename":"big-Q8_0.gguf","size":3000,"lfs":{"sha256":"' + StringOfChar('a', 64) + '","size":3000}},' +
    '{"rfilename":"small-Q4_K_M.gguf","size":1000,"lfs":{"sha256":"' + StringOfChar('B', 64) + '","size":1000}},' +
    '{"rfilename":"Q4/s-00002-of-00002.gguf","size":500},' +
    '{"rfilename":"Q4/s-00001-of-00002.gguf","size":400,"lfs":{"sha256":"short"}},' +
    '{"rfilename":"Q2/t-00001-of-00003.gguf","size":10},' +
    '{"rfilename":"../evil.gguf","size":1}]}';
  Files := ParseHubFiles(JSON);
  CheckEq(Length(Files), 4, 'files: GGUFs, a sharded model once, no bad path');
  CheckEq(Files[0].Path, 'Q2/t-00001-of-00003.gguf', 'files: smallest first');
  Check(not Files[0].Complete and (Files[0].Parts = 3), 'files: parts missing from the list');
  CheckEq(Files[1].Path, 'Q4/s-00001-of-00002.gguf', 'files: the first part stands for the model');
  CheckEq(Files[1].Size, 900, 'files: parts summed');
  Check(Files[1].Complete and (Files[1].Parts = 2), 'files: both parts');
  CheckEq(Files[2].Path, 'small-Q4_K_M.gguf', 'files: order');
  CheckEq(Files[3].Size, 3000, 'files: size');
  Parts := ParseHubParts(JSON, 'small-Q4_K_M.gguf');
  CheckEq(Length(Parts), 1, 'parts: one');
  CheckEq(Parts[0].Sha256, StringOfChar('b', 64), 'parts: hash in lower case');
  Parts := ParseHubParts(JSON, 'Q4/s-00001-of-00002.gguf');
  CheckEq(Length(Parts), 2, 'parts: two');
  CheckEq(Parts[0].Sha256, '', 'parts: a hash of the wrong length is no hash');
  CheckEq(Parts[1].Size, 500, 'parts: second size');
  CheckEq(Length(ParseHubParts(JSON, 'Q2/t-00001-of-00003.gguf')), 0, 'parts: incomplete model');
  CheckEq(Length(ParseHubParts(JSON, 'missing.gguf')), 0, 'parts: not listed');
  Check(not HubRepoGated(JSON), 'not gated');
  Check(HubRepoGated('{"gated":"auto"}'), 'gated');
  Check(not HubRepoGated('nonsense'), 'gated: not JSON');
end;

{ ---- DLLs ---- }

procedure PutU16(var B: TBytes; Ofs: Integer; V: Word);
begin
  B[Ofs] := V and $FF;
  B[Ofs + 1] := V shr 8;
end;

procedure PutU32(var B: TBytes; Ofs: Integer; V: Cardinal);
begin
  B[Ofs] := V and $FF;
  B[Ofs + 1] := (V shr 8) and $FF;
  B[Ofs + 2] := (V shr 16) and $FF;
  B[Ofs + 3] := (V shr 24) and $FF;
end;

(* A DLL as small as one can be and still name what it imports and
   exports: headers, one section, the two tables in it. Plus64 picks PE32+
   or PE32. *)
function MakeDllEx(Machine: Word; Plus64: Boolean; const Imports, Exports_: array of string): TBytes;
const
  PE = 64;
  RAW = $200;
  RVA = $1000;
var
  OptSize, Opt, Sec, Dirs, I, NameOfs, J, Size, Exp_, Ptrs: Integer;
begin
  { the imports in the first $400 bytes of the one section, the export
    table after them }
  Size := $400;
  if Length(Exports_) > 0 then
  begin
    Inc(Size, 40 + 4 * Length(Exports_));
    for I := 0 to High(Exports_) do Inc(Size, Length(Exports_[I]) + 1);
  end;
  SetLength(Result, RAW + Size);
  FillChar(Result[0], Length(Result), 0);
  Result[0] := Ord('M');
  Result[1] := Ord('Z');
  PutU32(Result, $3C, PE);
  Result[PE] := Ord('P');
  Result[PE + 1] := Ord('E');
  PutU16(Result, PE + 4, Machine);
  PutU16(Result, PE + 6, 1);
  if Plus64 then OptSize := 240 else OptSize := 224;
  PutU16(Result, PE + 20, OptSize);
  Opt := PE + 24;
  if Plus64 then
  begin
    PutU16(Result, Opt, $20B);
    Dirs := Opt + 112;
  end
  else
  begin
    PutU16(Result, Opt, $10B);
    Dirs := Opt + 96;
  end;
  PutU32(Result, Dirs - 4, 16);
  PutU32(Result, Dirs + 8, RVA);
  PutU32(Result, Dirs + 12, (Length(Imports) + 1) * 20);
  Sec := Opt + OptSize;
  PutU32(Result, Sec + 8, Size);
  PutU32(Result, Sec + 12, RVA);
  PutU32(Result, Sec + 16, Size);
  PutU32(Result, Sec + 20, RAW);
  if Length(Exports_) > 0 then
  begin
    Exp_ := $400;
    PutU32(Result, Dirs, RVA + Exp_);
    PutU32(Result, Dirs + 4, Size - $400);
    PutU32(Result, RAW + Exp_ + 24, Length(Exports_));      { NumberOfNames }
    Ptrs := Exp_ + 40;
    PutU32(Result, RAW + Exp_ + 32, RVA + Ptrs);            { AddressOfNames }
    NameOfs := Ptrs + 4 * Length(Exports_);
    for I := 0 to High(Exports_) do
    begin
      PutU32(Result, RAW + Ptrs + 4 * I, RVA + NameOfs);
      for J := 1 to Length(Exports_[I]) do
        Result[RAW + NameOfs + J - 1] := Ord(Exports_[I][J]);
      Inc(NameOfs, Length(Exports_[I]) + 1);
    end;
  end;
  NameOfs := (Length(Imports) + 1) * 20;
  for I := 0 to High(Imports) do
  begin
    PutU32(Result, RAW + I * 20, RVA + $300);          { the lookup table: anything not zero }
    PutU32(Result, RAW + I * 20 + 12, RVA + NameOfs);
    PutU32(Result, RAW + I * 20 + 16, RVA + $300);
    for J := 1 to Length(Imports[I]) do
      Result[RAW + NameOfs + J - 1] := Ord(Imports[I][J]);
    Inc(NameOfs, Length(Imports[I]) + 1);
  end;
end;

function MakeDll(Machine: Word; Plus64: Boolean; const Imports: array of string): TBytes;
begin
  Result := MakeDllEx(Machine, Plus64, Imports, []);
end;

(* llama.dll as the pinned release has it: every function Studio calls,
   less the ones named in Without. *)
function MakeLlamaDll(const Imports, Without: array of string): TBytes;
var
  Names: array of string;
  I, J: Integer;
  Skip: Boolean;
begin
  SetLength(Names, 0);
  for I := 0 to LlamaRequiredCount - 1 do
  begin
    Skip := False;
    for J := 0 to High(Without) do
      if Without[J] = LlamaRequiredName(I) then Skip := True;
    if Skip then Continue;
    SetLength(Names, Length(Names) + 1);
    Names[High(Names)] := LlamaRequiredName(I);
  end;
  SetLength(Names, Length(Names) + 1);
  Names[High(Names)] := 'llama_something_else';
  Result := MakeDllEx($8664, True, Imports, Names);
end;

procedure WriteBytes(const Path: string; const B: TBytes);
var
  FS: TFileStream;
begin
  FS := TFileStream.Create(Path, fmCreate);
  try
    if Length(B) > 0 then FS.WriteBuffer(B[0], Length(B));
  finally
    FS.Free;
  end;
end;

function TempDir(const Name: string): string;
begin
  Result := IncludeTrailingPathDelimiter(GetTempDir) + 'pasclaw-local-models-' +
    IntToStr(GetProcessID) + '-' + Name;
  ForceDirectories(Result);
end;

procedure RemoveDirAll(const Dir: string);
var
  SR: TSearchRec;
begin
  if FindFirst(IncludeTrailingPathDelimiter(Dir) + '*', faAnyFile, SR) = 0 then
    try
      repeat
        if (SR.Name = '.') or (SR.Name = '..') then Continue;
        DeleteFile(IncludeTrailingPathDelimiter(Dir) + SR.Name);
      until FindNext(SR) <> 0;
    finally
      FindClose(SR);
    end;
  RemoveDir(Dir);
end;

procedure TestDlls;
var
  M: TBytesStream;
  Info: TPeInfo;
  Dir, Dir2, Old, Empty: string;
  C: TLocalDllCheck;
  Dirs, Names: TLocalStrings;
  I: Integer;
begin
  M := TBytesStream.Create(MakeDll($8664, True,
    ['ggml.dll', 'ggml-base.dll', 'KERNEL32.dll', 'MSVCP140.dll']));
  try
    Info := ReadPeInfo(M);
  finally
    M.Free;
  end;
  Check(Info.Valid, 'PE: valid');
  CheckEq(Info.Machine, $8664, 'PE: x64');
  CheckEq(Length(Info.Imports), 4, 'PE: four imports');
  if Length(Info.Imports) = 4 then
  begin
    CheckEq(Info.Imports[0], 'ggml.dll', 'PE: first import');
    CheckEq(Info.Imports[3], 'MSVCP140.dll', 'PE: last import');
  end;
  M := TBytesStream.Create(MakeDll($014C, False, ['a.dll']));
  try
    Info := ReadPeInfo(M);
  finally
    M.Free;
  end;
  Check(Info.Valid and (Info.Machine = $014C) and (Length(Info.Imports) = 1), 'PE32: machine and import');
  M := TBytesStream.Create(TEncoding.UTF8.GetBytes('this is not a DLL at all'));
  try
    Info := ReadPeInfo(M);
  finally
    M.Free;
  end;
  Check(not Info.Valid, 'PE: text is not one');
  M := TBytesStream.Create(Copy(MakeDll($8664, True, ['a.dll']), 0, 100));
  try
    Info := ReadPeInfo(M);
  finally
    M.Free;
  end;
  Check(Length(Info.Imports) = 0, 'PE: a cut file gives no imports and does not crash');
  CheckEq(PeMachineName($8664), '64-bit (x64)', 'machine name');
  CheckEq(PeMachineName($014C), '32-bit (x86)', 'machine name x86');

  Dirs := LlamaDllDirs('', '/opt/studio');
  CheckEq(Length(Dirs), 2, 'dirs without a setting');
  CheckEq(Dirs[0], '/opt/studio' + PathDelim + 'llamacpp', 'llamacpp beside the exe first');
  CheckEq(Dirs[1], '/opt/studio', 'then beside the exe');
  Dirs := LlamaDllDirs(' /my/dlls/ ', '/opt/studio/');
  CheckEq(Length(Dirs), 3, 'dirs with a setting');
  CheckEq(Dirs[0], '/my/dlls', 'the configured folder first');

  { the export table }
  M := TBytesStream.Create(MakeDllEx($8664, True, ['ggml.dll'], ['llama_decode', 'llama_free', 'llama_tokenize']));
  try
    Names := ReadPeExports(M);
    Info := ReadPeInfo(M);
  finally
    M.Free;
  end;
  CheckEq(Length(Names), 3, 'PE: three exports');
  if Length(Names) = 3 then
  begin
    CheckEq(Names[0], 'llama_decode', 'PE: first export');
    CheckEq(Names[2], 'llama_tokenize', 'PE: last export');
  end;
  Check((Length(Info.Imports) = 1) and (Info.Imports[0] = 'ggml.dll'), 'PE: imports beside exports');
  M := TBytesStream.Create(MakeDll($8664, True, ['a.dll']));
  try
    Check(Length(ReadPeExports(M)) = 0, 'PE: no export table, no names');
  finally
    M.Free;
  end;
  M := TBytesStream.Create(Copy(MakeDllEx($8664, True, [], ['a', 'b']), 0, $200 + $400 + 44));
  try
    Check(Length(ReadPeExports(M)) = 0, 'PE: a cut export table does not crash');
  finally
    M.Free;
  end;
  M := TBytesStream.Create(TEncoding.UTF8.GetBytes('this is not a DLL at all, whatever its name may say about it......'));
  try
    Check(Length(ReadPeExports(M)) = 0, 'PE: text has no exports');
  finally
    M.Free;
  end;
  Check(LlamaRequiredCount >= 30, 'the functions Studio calls');
  CheckEq(LOCAL_DLL_LLAMA_BUILD, LLAMA_TAG, 'the build named to the user is the one the records are pinned to');
  Check(Pos(LLAMA_TAG, LOCAL_DLL_ZIP) > 0, 'and so is the zip');
  Check(Pos(LLAMA_TAG, LOCAL_DLL_RELEASES_URL) > 0, 'and the link');

  { the DLLs of the release zip }
  Dir := TempDir('dll-ok');
  WriteBytes(Dir + PathDelim + 'llama.dll', MakeLlamaDll(
    ['ggml.dll', 'ggml-base.dll', 'KERNEL32.dll', 'MSVCP140.dll', 'api-ms-win-crt-heap-l1-1-0.dll'], []));
  WriteBytes(Dir + PathDelim + 'ggml.dll', MakeDll($8664, True, ['ggml-base.dll', 'KERNEL32.dll']));
  WriteBytes(Dir + PathDelim + 'ggml-base.dll', MakeDll($8664, True,
    ['libomp.dll', 'KERNEL32.dll', 'VCRUNTIME140.dll']));
  WriteBytes(Dir + PathDelim + 'libomp.dll', MakeDll($8664, True, ['KERNEL32.dll', 'PSAPI.DLL']));
  WriteBytes(Dir + PathDelim + 'ggml-cpu-haswell.dll', MakeDll($8664, True,
    ['ggml-base.dll', 'libomp.dll', 'ADVAPI32.dll']));
  WriteBytes(Dir + PathDelim + 'ggml-cpu-x64.dll', MakeDll($8664, True, ['ggml-base.dll', 'libomp.dll']));
  { not a backend, and not looked at }
  WriteBytes(Dir + PathDelim + 'llama-server.exe', TEncoding.UTF8.GetBytes('MZ'));
  C := CheckLlamaDir(Dir);
  Check(C.Ok, 'the release zip is accepted: ' + C.Message);
  Check(C.NeedsRuntime, 'it needs the C++ runtime');
  CheckEq(Length(C.Missing), 0, 'nothing missing');
  CheckEq(Length(C.CpuBackends), 2, 'both CPU backends are seen');
  Check(not C.WrongBuild, 'and the build is not doubted');

  { a backend plugin needs what it imports }
  DeleteFile(Dir + PathDelim + 'ggml-cpu-x64.dll');
  WriteBytes(Dir + PathDelim + 'ggml-cpu-zen4.dll', MakeDll($8664, True, ['ggml-base.dll', 'other.dll']));
  C := CheckLlamaDir(Dir);
  Check(not C.Ok and (Length(C.Missing) = 1) and (C.Missing[0] = 'other.dll'), 'a plugin''s import is missed');
  Check(Pos('other.dll (needed by ggml-cpu-zen4.dll)', C.Message) > 0, 'and who needs it: ' + C.Message);
  Check(Pos('CPU backend', C.Message) = 0, 'a CPU backend is there, and is not asked for');
  DeleteFile(Dir + PathDelim + 'ggml-cpu-zen4.dll');

  { a file missing and no CPU backend either: both are said at once }
  RenameFile(Dir + PathDelim + 'ggml-cpu-haswell.dll', Dir + PathDelim + 'haswell.keep');
  RenameFile(Dir + PathDelim + 'libomp.dll', Dir + PathDelim + 'libomp.keep');
  C := CheckLlamaDir(Dir);
  Check(not C.Ok and (Pos('libomp.dll (needed by ggml-base.dll)', C.Message) > 0),
    'a missing file is named: ' + C.Message);
  Check(Pos('and a CPU backend (ggml-cpu-*.dll)', C.Message) > 0, 'and the missing backend with it');
  RenameFile(Dir + PathDelim + 'haswell.keep', Dir + PathDelim + 'ggml-cpu-haswell.dll');
  RenameFile(Dir + PathDelim + 'libomp.keep', Dir + PathDelim + 'libomp.dll');

  { no CPU backend at all: llama.dll would load and then run nothing }
  DeleteFile(Dir + PathDelim + 'ggml-cpu-haswell.dll');
  C := CheckLlamaDir(Dir);
  Check(not C.Ok and C.Present, 'a folder without a CPU backend is refused');
  CheckEq(Length(C.CpuBackends), 0, 'none is seen');
  Check((Length(C.Missing) = 1) and (C.Missing[0] = 'ggml-cpu-*.dll'), 'the missing thing is named');
  Check(Pos('no CPU backend', C.Message) > 0, 'and the message says so: ' + C.Message);
  Check(Pos(LOCAL_DLL_ZIP, C.Message) > 0, 'and names the zip');
  { a build that links its one CPU backend in is as good }
  WriteBytes(Dir + PathDelim + 'ggml-cpu.dll', MakeDll($8664, True, ['ggml-base.dll']));
  C := CheckLlamaDir(Dir);
  Check(C.Ok and (Length(C.CpuBackends) = 1), 'ggml-cpu.dll counts as a CPU backend: ' + C.Message);
  DeleteFile(Dir + PathDelim + 'ggml-cpu.dll');
  { a file that only looks like one does not }
  WriteBytes(Dir + PathDelim + 'ggml-cpu-readme.txt', TEncoding.UTF8.GetBytes('x'));
  WriteBytes(Dir + PathDelim + 'ggml-cuda.dll', MakeDll($8664, True, ['ggml-base.dll']));
  C := CheckLlamaDir(Dir);
  Check(not C.Ok and (Length(C.CpuBackends) = 0), 'a text file and a GPU backend are not CPU backends');
  DeleteFile(Dir + PathDelim + 'ggml-cpu-readme.txt');
  DeleteFile(Dir + PathDelim + 'ggml-cuda.dll');
  WriteBytes(Dir + PathDelim + 'ggml-cpu-haswell.dll', MakeDll($8664, True, ['ggml-base.dll', 'libomp.dll']));

  { something a DLL imports is gone: say so by name, and who wanted it }
  DeleteFile(Dir + PathDelim + 'libomp.dll');
  C := CheckLlamaDir(Dir);
  Check(not C.Ok and C.Present, 'a folder short of one DLL is refused');
  Check((Length(C.Missing) = 1) and (C.Missing[0] = 'libomp.dll'), 'the missing one is named');
  Check(Pos('libomp.dll (needed by ', C.Message) > 0, 'and who needs it: ' + C.Message);
  Check(Pos('CPU backend', C.Message) = 0, 'the backend is there and is not asked for');
  WriteBytes(Dir + PathDelim + 'libomp.dll', MakeDll($8664, True, ['KERNEL32.dll']));
  DeleteFile(Dir + PathDelim + 'ggml.dll');
  C := CheckLlamaDir(Dir);
  Check(not C.Ok and (Length(C.Missing) >= 1) and (C.Missing[0] = 'ggml.dll'), 'ggml.dll missing');
  WriteBytes(Dir + PathDelim + 'ggml.dll', MakeDll($8664, True, ['ggml-base.dll', 'KERNEL32.dll']));

  (* an older llama.cpp -- the Embarcadero bundle Studio used before: every
     DLL there, a CPU backend linked in, and llama.dll without the newer
     functions *)
  Old := TempDir('dll-old');
  WriteBytes(Old + PathDelim + 'llama.dll', MakeLlamaDll(['ggml.dll', 'ggml-base.dll'],
    ['llama_model_load_from_file', 'llama_init_from_model', 'llama_get_memory',
     'llama_memory_clear', 'llama_memory_seq_rm', 'llama_version']));
  WriteBytes(Old + PathDelim + 'ggml.dll', MakeDll($8664, True, ['ggml-cpu.dll', 'ggml-base.dll']));
  WriteBytes(Old + PathDelim + 'ggml-base.dll', MakeDll($8664, True, ['KERNEL32.dll']));
  WriteBytes(Old + PathDelim + 'ggml-cpu.dll', MakeDll($8664, True, ['ggml-base.dll']));
  C := CheckLlamaDir(Old);
  Check(not C.Ok and C.Present and C.WrongBuild, 'an older llama.dll is refused before it is loaded');
  CheckEq(Length(C.Missing), 0, 'though no file is missing');
  Check(Pos('is not llama.cpp ' + LLAMA_TAG, C.Message) > 0, 'the message names the build wanted: ' + C.Message);
  Check(Pos('llama_model_load_from_file', C.Message) > 0, 'and a function it lacks');
  Check(Pos('and 3 more', C.Message) > 0, 'and how many more');
  Check(Pos(LOCAL_DLL_ZIP, C.Message) > 0, 'and the zip to download');
  { one missing function is enough }
  WriteBytes(Old + PathDelim + 'llama.dll', MakeLlamaDll(['ggml.dll', 'ggml-base.dll'], ['llama_version']));
  C := CheckLlamaDir(Old);
  Check(not C.Ok and C.WrongBuild and (Pos('it lacks llama_version.', C.Message) > 0),
    'one function short: ' + C.Message);
  { a llama.dll whose exports cannot be read is left to the load-time check }
  WriteBytes(Old + PathDelim + 'llama.dll', MakeDll($8664, True, ['ggml.dll', 'ggml-base.dll']));
  C := CheckLlamaDir(Old);
  Check(C.Ok and not C.WrongBuild, 'no export table proves nothing: ' + C.Message);

  { 32-bit DLLs }
  Dir2 := TempDir('dll-x86');
  WriteBytes(Dir2 + PathDelim + 'llama.dll', MakeDll($014C, False, ['ggml.dll']));
  WriteBytes(Dir2 + PathDelim + 'ggml.dll', MakeDll($014C, False, ['KERNEL32.dll']));
  C := CheckLlamaDir(Dir2);
  Check(not C.Ok and (Length(C.WrongArch) = 2), '32-bit DLLs are refused');
  Check(Pos('32-bit', C.Message) > 0, 'and the message says 32-bit: ' + C.Message);
  WriteBytes(Dir2 + PathDelim + 'ggml.dll', TEncoding.UTF8.GetBytes('<html>404</html>'));
  C := CheckLlamaDir(Dir2);
  Check(Pos('not a Windows DLL', C.Message) > 0, 'a web page saved as a DLL: ' + C.Message);

  Empty := TempDir('dll-none');
  C := CheckLlamaDir(Empty);
  Check(not C.Ok and not C.Present, 'an empty folder has no llama.dll');
  Check(Pos('llama.dll is not in', C.Message) > 0, 'and the message says so');
  C := FindLlamaDir([Empty, Dir2]);
  Check(not C.Ok and C.Present and (C.Dir = Dir2), 'the diagnosis is of the folder that has llama.dll');
  C := FindLlamaDir([Empty]);
  Check(not C.Ok and (Pos(Empty, C.Message) > 0), 'not found: the folders tried are named');
  C := FindLlamaDir([Empty, Dir2, Dir]);
  Check(C.Ok and (C.Dir = Dir), 'the first complete folder wins');

  Check(LocalDllBundleCount = 3, 'three files of the release');
  CheckEq(LocalDllBundleName(0), LOCAL_DLL_ZIP, 'the CPU zip first');
  Check(Pos('tested with', LocalDllBundleWhen(0)) > 0, 'and it is the tested one');
  for I := 1 to LocalDllBundleCount - 1 do
  begin
    Check(Pos(LLAMA_TAG, LocalDllBundleName(I)) > 0, 'of the pinned release: ' + LocalDllBundleName(I));
    Check(Pos('Not tested', LocalDllBundleWhen(I)) > 0, 'a GPU file is said to be untested');
  end;
  Check(Pos(LOCAL_DLL_RELEASES_URL, LocalDllHelpText) > 0, 'the help names the release page');
  Check(Pos(LOCAL_DLL_ZIP, LocalDllHelpText) > 0, 'and the zip');
  Check(Pos('ggml-cpu-*.dll', LocalDllHelpText) > 0, 'and the backend plugins');
  Check(Pos('Embarcadero', LocalDllHelpText) > 0, 'and that the old bundle no longer works');
  RemoveDirAll(Dir);
  RemoveDirAll(Dir2);
  RemoveDirAll(Old);
  RemoveDirAll(Empty);
end;

{ ---- memory, settings, text ---- }

procedure TestMemory;
const
  GB = Int64(1024) * 1024 * 1024;
var
  Text: string;
  Total, Free_: Int64;
begin
  Check(LocalRamNeedBytes(GB, 4096) > GB, 'needs more than the file');
  Check(LocalRamNeedBytes(GB, 32768) > LocalRamNeedBytes(GB, 4096), 'a larger window needs more');
  Check(LocalRamNeedBytes(4 * GB, 4096) > LocalRamNeedBytes(GB, 4096), 'a larger file needs more');
  Check(LocalRamNeedBytes(GB, 4096) < 2 * GB, 'a 1 GB model at 4096 fits in 2 GB');
  Check(LocalRamCheck(GB, 4096, 8 * GB, 16 * GB, Text) = lrvOk, 'fits');
  Check(Pos('is free', Text) > 0, 'fits: says what is free');
  Check(LocalRamCheck(6 * GB, 4096, 4 * GB, 16 * GB, Text) = lrvTight, 'tight');
  Check(Pos('Close other programs', Text) > 0, 'tight: what to do');
  Check(LocalRamCheck(20 * GB, 4096, 4 * GB, 16 * GB, Text) = lrvTooBig, 'too big');
  Check(Pos('this computer has', Text) > 0, 'too big: says why');
  Check(LocalRamCheck(GB, 4096, 0, 0, Text) = lrvUnknown, 'unknown memory');
  Check(Pos('Needs about', Text) > 0, 'unknown: still says the need');
  {$IFDEF LINUX}
  Check(LocalSystemMemory(Total, Free_) and (Total > 0) and (Free_ > 0) and (Free_ <= Total),
    'this machine''s memory');
  {$ENDIF}
  CheckEq(ClampCtx(0), 4096, 'ctx default');
  CheckEq(ClampCtx(100), 512, 'ctx floor');
  CheckEq(ClampCtx(8192), 8192, 'ctx kept');
  CheckEq(ClampCtx(10000000), 131072, 'ctx ceiling');
  CheckEq(ClampGpuLayers(-5), -1, 'gpu layers floor');
  CheckEq(ClampGpuLayers(33), 33, 'gpu layers kept');
  CheckEq(ClampThreads(-1, 8), 0, 'threads floor');
  CheckEq(ClampThreads(64, 8), 16, 'threads: twice the cores at most');
  CheckEq(ClampThreads(4, 8), 4, 'threads kept');
  CheckEq(LocalBytesText(0), '0 bytes', 'bytes');
  CheckEq(LocalBytesText(1536), '2 KB', 'KB rounded');
  CheckEq(LocalBytesText(258 * 1024 * 1024), '258 MB', 'MB');
  CheckEq(LocalBytesText(1717986918), '1.6 GB', 'GB with a tenth');
  CheckEq(LocalBytesText(2 * GB), '2 GB', 'GB whole');
  CheckEq(LocalSpeedText(12.44), '12.4 tokens/s', 'speed');
  CheckEq(LocalSpeedText(0), '', 'no speed');
  CheckEq(LocalPercent(50, 200), 25, 'percent');
  CheckEq(LocalPercent(300, 200), 100, 'percent capped');
  CheckEq(LocalPercent(1, 0), 0, 'percent of nothing');
  CheckEq(LocalProgressText(GB div 2, GB, 12 * 1024 * 1024, 2, 3),
    '50% of 1 GB, 12 MB/s, part 2 of 3', 'progress text');
  CheckEq(LocalProgressText(100, 0, 0, 1, 1), '100 bytes', 'progress without a total');
end;

procedure TestFit;
var
  C: TCounter;
  M, R: TLocalMsgs;
  Dropped: Integer;
  SysCut: Boolean;
  PP, TG: Double;
begin
  C := TCounter.Create;
  try
    { each message: 40 characters = 10 tokens, plus 2 for its markers }
    SetLength(M, 6);
    M[0] := LocalMsg('system', StringOfChar('s', 40));
    M[1] := LocalMsg('user', StringOfChar('a', 40));
    M[2] := LocalMsg('assistant', StringOfChar('b', 40));
    M[3] := LocalMsg('user', StringOfChar('c', 40));
    M[4] := LocalMsg('assistant', StringOfChar('d', 40));
    M[5] := LocalMsg('user', StringOfChar('e', 40));
    R := FitMessages(M, 1000, 2, C.Count, Dropped, SysCut);
    Check((Length(R) = 6) and (Dropped = 0) and not SysCut, 'all fits: nothing dropped');
    { 12 for the system, three more at 12 each = 48 }
    R := FitMessages(M, 48, 2, C.Count, Dropped, SysCut);
    CheckEq(Dropped, 2, 'two oldest dropped');
    CheckEq(Length(R), 4, 'system and the three newest');
    Check((R[0].Role = 'system') and (R[1].Content[1] = 'c') and (R[3].Content[1] = 'e'),
      'the newest are kept, in order');
    { one token short of three: the assistant turn left on top goes too }
    R := FitMessages(M, 47, 2, C.Count, Dropped, SysCut);
    CheckEq(Length(R), 2, 'an assistant turn does not open the conversation');
    Check(R[1].Content[1] = 'e', 'the last user message stays');
    CheckEq(Dropped, 4, 'dropped counts it');
    { no room at all: the last message is still sent }
    R := FitMessages(M, 5, 2, C.Count, Dropped, SysCut);
    Check(SysCut, 'the system prompt is cut when it is over half the window');
    Check((Length(R) = 2) and (R[1].Content[1] = 'e'), 'the last message is always kept');
    { a long system prompt is cut to half the budget, from its end }
    M[0] := LocalMsg('system', 'HEAD' + StringOfChar('x', 4000));
    R := FitMessages(M, 200, 2, C.Count, Dropped, SysCut);
    Check(SysCut, 'long system prompt cut');
    Check(C.Count(R[0].Content) + 2 <= 100, 'to half the budget');
    Check(Copy(R[0].Content, 1, 4) = 'HEAD', 'its beginning is what is kept');
    Check(Length(R) > 2, 'and the conversation still has room');
    { several system messages become one }
    SetLength(M, 3);
    M[0] := LocalMsg('system', 'one');
    M[1] := LocalMsg('user', 'hello');
    M[2] := LocalMsg('system', 'two');
    R := FitMessages(M, 1000, 2, C.Count, Dropped, SysCut);
    CheckEq(Length(R), 2, 'system messages joined');
    Check((Pos('one', R[0].Content) > 0) and (Pos('two', R[0].Content) > 0), 'both texts are in it');
    CheckEq(Dropped, 0, 'joining drops nothing');
    { no counter: the estimate }
    R := FitMessages(M, 1000, 2, nil, Dropped, SysCut);
    CheckEq(Length(R), 2, 'works without a counter');
    SetLength(M, 0);
    R := FitMessages(M, 1000, 2, C.Count, Dropped, SysCut);
    CheckEq(Length(R), 0, 'nothing in, nothing out');
  finally
    C.Free;
  end;
  CheckEq(EstimateTokens(''), 1, 'estimate: never zero');
  CheckEq(EstimateTokens('abcdefgh'), 2, 'estimate: a quarter');
  CheckEq(ReplyBudget(4096, 1000, 0), 512, 'reply: the default');
  CheckEq(ReplyBudget(4096, 1000, 8192), 3088, 'reply: what the window has left');
  CheckEq(ReplyBudget(4096, 1000, 200), 200, 'reply: the request''s limit');
  CheckEq(ReplyBudget(4096, 4090, 200), 64, 'reply: never under the floor');
  LocalSpeeds(100, 51, 2000, 7000, PP, TG);
  Check(Abs(PP - 50) < 0.01, 'prompt speed from the time to the first token');
  Check(Abs(TG - 10) < 0.01, 'generation speed from the rest, less the first token');
  LocalSpeeds(0, 0, 0, 0, PP, TG);
  Check((PP = 0) and (TG = 0), 'no tokens, no speed');
end;

{ ---- relay ---- }

procedure TestRelay;
var
  Req: TLocalRelayRequest;
  JSON, Buf, Prev, Cfg, Back: string;
  Frames: TLocalStrings;
  Root, P: TJsonObject;
  Arr: TJsonArray;
begin
  JSON := '{"id":"req_1","model":"smollm2","session_id":"s1","messages":[' +
    '{"role":"system","content":"Be brief."},' +
    '{"role":"user","content":"Read foo.pas"},' +
    '{"role":"assistant","content":"","tool_calls":[{"id":"c1","type":"function","function":{"name":"fs_read","arguments":"{\"path\":\"foo.pas\"}"}}]},' +
    '{"role":"tool","tool_call_id":"c1","name":"fs_read","content":"unit foo;"},' +
    '{"role":"user","content":""},' +
    '{"role":"user","content":"What is it?"}],' +
    '"tools":[{"name":"fs_read","description":"d","parameters":"{}"},{"name":"x","description":"","parameters":"{}"}],' +
    '"options":{"max_tokens":300,"temperature":"0,7","system_prompt":"ignored: the messages have one"}}';
  Check(ParseRelayRequest(JSON, Req), 'request parsed');
  CheckEq(Req.Id, 'req_1', 'id');
  CheckEq(Req.Model, 'smollm2', 'model');
  CheckEq(Req.Session, 's1', 'session');
  CheckEq(Req.MaxTokens, 300, 'max tokens');
  Check(Abs(Req.Temperature - 0.7) < 0.001, 'temperature, comma or point');
  CheckEq(Req.Tools, 2, 'tools counted');
  CheckEq(Length(Req.Msgs), 5, 'an empty user message is left out');
  if Length(Req.Msgs) = 5 then
  begin
    CheckEq(Req.Msgs[0].Role, 'system', 'system first');
    CheckEq(Req.Msgs[0].Content, 'Be brief.', 'the messages'' own system prompt');
    CheckEq(Req.Msgs[2].Role, 'assistant', 'the tool call stays an assistant turn');
    Check(Pos('[called tool fs_read with {"path":"foo.pas"}]', Req.Msgs[2].Content) > 0,
      'and says what was called: ' + Req.Msgs[2].Content);
    CheckEq(Req.Msgs[3].Role, 'user', 'a tool result reaches the model as a user message');
    Check(Pos('[result of fs_read]', Req.Msgs[3].Content) = 1, 'that says what it is');
    Check(Pos('unit foo;', Req.Msgs[3].Content) > 0, 'with the result');
  end;
  Check(ParseRelayRequest('{"id":"r2","messages":[{"role":"user","content":"hi"}],' +
    '"options":{"system_prompt":"From options.","temperature":"1.5"}}', Req), 'request with options only');
  Check((Length(Req.Msgs) = 2) and (Req.Msgs[0].Role = 'system') and
    (Req.Msgs[0].Content = 'From options.'), 'the options'' system prompt when the messages have none');
  CheckEq(Req.MaxTokens, 0, 'no max tokens stated');
  Check(Abs(Req.Temperature - 1.5) < 0.001, 'temperature with a point');
  Check(ParseRelayRequest('{"id":"r3","messages":[]}', Req) and (Req.Temperature < 0),
    'no temperature stated');
  Check(ParseRelayRequest('{"id":"r4","options":{"temperature":"hot","max_tokens":-5}}', Req) and
    (Req.Temperature < 0) and (Req.MaxTokens = 0), 'nonsense options are not stated');
  Check(not ParseRelayRequest('{"model":"m"}', Req), 'no id: not a request');
  Check(not ParseRelayRequest('not json', Req), 'not JSON: not a request');

  Root := JsonTryParse(RelayAnswerJSON('Hello "there"', 'length', 47, 8));
  Check(Root <> nil, 'answer is JSON');
  if Root <> nil then
  begin
    CheckEq(Root.GetStr('content', ''), 'Hello "there"', 'answer content');
    CheckEq(Root.GetStr('finish_reason', ''), 'length', 'finish reason');
    P := Root.ChildObject('usage');
    Check((P <> nil) and (P.GetInt('prompt_tokens', 0) = 47) and
      (P.GetInt('completion_tokens', 0) = 8), 'usage');
    P.Free;
    Check(not Root.Has('tool_calls'), 'no tool calls: text only');
    Check(not Root.Has('error'), 'no error in an answer');
    Root.Free;
  end;
  CheckEq(JsonReadStr(RelayAnswerJSON('x', '', 1, 1), 'finish_reason', ''), 'stop', 'finish reason defaults to stop');
  CheckEq(JsonReadStr(RelayErrorJSON('boom'), 'error', ''), 'boom', 'error envelope');
  Check(JsonReadStr(RelayErrorJSON(''), 'error', '') <> '', 'an error always says something');
  Check(Pos('"content"', RelayErrorJSON('boom')) = 0, 'no content in an error');

  CheckEq(RelayBackoffMs(1), 1000, 'backoff 1');
  CheckEq(RelayBackoffMs(2), 2000, 'backoff 2');
  CheckEq(RelayBackoffMs(5), 16000, 'backoff 5');
  CheckEq(RelayBackoffMs(6), 30000, 'backoff capped');
  CheckEq(RelayBackoffMs(60), 30000, 'backoff stays capped');
  CheckEq(RelayBackoffMs(0), 1000, 'backoff floor');

  Buf := '';
  Frames := RelayTakeFrames(Buf, 'data: {"id":"a"}'#10#10'data: {"id"');
  Check((Length(Frames) = 1) and (Frames[0] = '{"id":"a"}'), 'one whole frame');
  Frames := RelayTakeFrames(Buf, ':"b"}'#13#10#13#10': keepalive'#10#10);
  Check((Length(Frames) = 1) and (Frames[0] = '{"id":"b"}'), 'a frame cut in two, CRLF, a comment');
  CheckEq(Buf, '', 'nothing left over');
  Frames := RelayTakeFrames(Buf, 'event: x'#10'data:{"id":"c"}'#10#10'data: 1'#10'data: 2'#10#10);
  Check((Length(Frames) = 2) and (Frames[0] = '{"id":"c"}') and (Frames[1] = '1'#10'2'),
    'no space after the colon; two data lines are one payload');
  Frames := RelayTakeFrames(Buf, 'data: partial');
  Check((Length(Frames) = 0) and (Buf = 'data: partial'), 'an unfinished frame waits');

  { config }
  Cfg := '{"default_provider":"hosted","default_model":"big-model","context_window":128000,' +
    '"max_iterations":25,"providers":[{"name":"hosted","kind":"custom","api_key":"sk-***","model":"big-model"}]}';
  Check(not ConfigUsesLocalModel(Cfg, 'smol'), 'not on the local model yet');
  Cfg := ConfigWithLocalModel(Cfg, 'smol', 2048, Prev);
  Root := JsonTryParse(Cfg);
  Check(Root <> nil, 'config with the local model is JSON');
  if Root <> nil then
  begin
    CheckEq(Root.GetStr('default_provider', ''), 'local', 'default provider is local');
    CheckEq(Root.GetStr('default_model', ''), 'smol', 'default model');
    CheckEq(Root.GetInt('context_window', 0), 2048, 'the window is the model''s');
    CheckEq(Root.GetInt('max_iterations', 0), 25, 'other settings untouched');
    Arr := Root.ChildArray('providers');
    Check((Arr <> nil) and (Arr.Count = 2), 'the local provider is added');
    if (Arr <> nil) and (Arr.Count = 2) then
    begin
      P := Arr.ItemObject(0);
      Check((P.GetStr('name', '') = 'hosted') and (P.GetStr('api_key', '') = 'sk-***'),
        'the other provider goes back as it came, mask and all');
      P.Free;
      P := Arr.ItemObject(1);
      Check((P.GetStr('name', '') = 'local') and (P.GetStr('kind', '') = 'relay') and
        (P.GetStr('model', '') = 'smol'), 'local is a relay provider serving the model');
      P.Free;
    end;
    Arr.Free;
    Root.Free;
  end;
  Check(ConfigUsesLocalModel(Cfg, 'SMOL'), 'now on the local model');
  Check(not ConfigUsesLocalModel(Cfg, 'other'), 'but not on another');
  Check(ConfigOnLocalProvider(Cfg), 'on the local provider');
  CheckEq(JsonReadStr(Prev, 'default_provider', ''), 'hosted', 'previous provider remembered');
  CheckEq(JsonReadInt(Prev, 'context_window', 0), 128000, 'previous window remembered');
  { a second model: the provider is updated, not added again }
  Back := ConfigWithLocalModel(Cfg, 'qwen', 4096, Buf);
  Root := JsonTryParse(Back);
  Arr := Root.ChildArray('providers');
  Check(Arr.Count = 2, 'local is not added twice');
  CheckEq(Buf, '', 'and "local" is not remembered as what was there before');
  P := Arr.ItemObject(1);
  CheckEq(P.GetStr('model', ''), 'qwen', 'its model is the new one');
  P.Free;
  Arr.Free;
  Root.Free;
  Back := ConfigWithoutLocalModel(Cfg, Prev);
  CheckEq(JsonReadStr(Back, 'default_provider', ''), 'hosted', 'switched back: provider');
  Check(not ConfigOnLocalProvider(Back), 'and off the local provider');
  CheckEq(JsonReadStr(Back, 'default_model', ''), 'big-model', 'switched back: model');
  CheckEq(JsonReadInt(Back, 'context_window', 0), 128000, 'switched back: window');
  Back := ConfigWithoutLocalModel(Cfg, '');
  CheckEq(JsonReadStr(Back, 'default_provider', 'x'), '', 'nothing remembered: the default is cleared');
  CheckEq(JsonReadInt(Back, 'context_window', 7), 0, 'and the window');
  Back := ConfigWithoutLocalModel(Cfg, '{"default_provider":"local","default_model":"smol"}');
  CheckEq(JsonReadStr(Back, 'default_provider', 'x'), '', 'never switched back to local itself');
  CheckEq(ConfigWithLocalModel('oops', 'm', 1, Prev), '', 'config that is not JSON is left alone');
end;

{ ---- SHA-256 ---- }

procedure TestSha;
var
  H: TLocalSha256;
  S: AnsiString;
  I: Integer;
  M: TMemoryStream;
begin
  CheckEq(Sha256OfText(''), 'e3b0c44298fc1c149afbf4c8996fb92427ae41e4649b934ca495991b7852b855', 'sha256 of nothing');
  CheckEq(Sha256OfText('abc'), 'ba7816bf8f01cfea414140de5dae2223b00361a396177a9cb410ff61f20015ad', 'sha256 abc');
  CheckEq(Sha256OfText('abcdbcdecdefdefgefghfghighijhijkijkljklmklmnlmnomnopnopq'),
    '248d6a61d20638b8e5c026930c3e6039a33ce45964ff2167f6ecedd419db06c1', 'sha256 two blocks');
  SetLength(S, 1000000);
  FillChar(S[1], Length(S), 'a');
  CheckEq(Sha256OfText(S), 'cdc76e5c9914fb9281a1c7e284d73e67f1809a48a497200e046d39ccc7112cd0', 'sha256 a million a');
  { the same in uneven pieces: 1, 2, 3 ... bytes }
  H.Init;
  I := 1;
  while I <= Length(S) do
  begin
    if I + (I mod 131) > Length(S) then
      H.Update(S[I], Length(S) - I + 1)
    else
      H.Update(S[I], (I mod 131) + 1);
    Inc(I, (I mod 131) + 1);
  end;
  CheckEq(H.Final, 'cdc76e5c9914fb9281a1c7e284d73e67f1809a48a497200e046d39ccc7112cd0', 'sha256 in pieces');
  { lengths around the padding boundary }
  CheckEq(Sha256OfText(StringOfChar(AnsiChar('x'), 55)),
    'd5e285683cd4efc02d021a5c62014694958901005d6f71e89e0989fac77e4072', 'sha256 at the padding boundary (55 bytes)');
  M := TMemoryStream.Create;
  try
    M.WriteBuffer(S[1], 3);
    M.Position := 0;
    CheckEq(Sha256OfStream(M), Sha256OfText('aaa'), 'stream and text agree');
  finally
    M.Free;
  end;
end;

{ ---- host ---- }

procedure TestHost;
var
  E: TFakeLocalEngine;
  H: TLocalModelHost;
  O: TLocalLoadOptions;
  S: TLocalHostStatus;
  M: TLocalMsgs;
  Text, Err: string;
  St: TLocalGenStats;
  I: Integer;
begin
  E := TFakeLocalEngine.Create;
  H := TLocalModelHost.Create(E, True);
  try
    S := H.Status;
    Check(S.State = lhEmpty, 'starts empty');
    CheckEq(LocalHostStateText(S), 'No model loaded', 'empty text');
    SetLength(M, 1);
    M[0] := LocalMsg('user', 'hello there');
    Check(not H.Run(M, 10, 0, '', Text, St, Err) and (Err = 'no model is loaded'), 'no model: a run says so');
    Check(not H.BenchmarkAsync, 'no model: no benchmark');

    O.NCtx := 100;        { clamped up }
    O.NGpuLayers := -9;   { clamped }
    O.NThreads := 0;
    O.ChatFormat := 'not-a-format';
    O.DllDir := '';
    O.EngineLog := False;
    Check(H.LoadAsync('/models/SmolLM2-360M-Instruct-Q4_K_M.gguf', O), 'load starts');
    H.WaitIdle;
    S := H.Status;
    Check(S.State = lhReady, 'ready after the load');
    CheckEq(S.ModelId, 'smollm2-360m-instruct-q4_k_m', 'model id');
    CheckEq(S.NCtx, 512, 'window clamped');
    CheckEq(E.LoadedOptions.NCtx, 512, 'and that is what the engine got');
    CheckEq(E.LoadedOptions.NGpuLayers, -1, 'gpu layers clamped');
    CheckEq(E.LoadedOptions.ChatFormat, LOCAL_FORMAT_AUTO, 'an unknown format becomes the model''s own');
    CheckEq(LocalHostStateText(S), 'Ready: smollm2-360m-instruct-q4_k_m', 'ready text');

    Check(H.Run(M, 50, 0.5, 'Request', Text, St, Err), 'a run answers: ' + Err);
    CheckEq(Text, 'You said: hello there', 'the echo');
    CheckEq(St.ReplyTokens, 4, 'tokens counted');
    CheckEq(St.FinishReason, 'stop', 'finished');
    S := H.Status;
    Check((S.State = lhReady) and S.HasLast and (S.Runs = 1), 'status after a run');
    CheckEq(S.Last.ReplyTokens, 4, 'last run in the status');

    { a limit }
    Check(H.Run(M, 2, 0, '', Text, St, Err), 'a short run');
    CheckEq(E.LastMaxTokens, 64, 'the reply budget has a floor');
    { a conversation longer than the window is cut before the engine sees it }
    SetLength(M, 200);
    for I := 0 to High(M) do
      if Odd(I) then M[I] := LocalMsg('assistant', 'answer number ' + IntToStr(I))
      else M[I] := LocalMsg('user', 'question number ' + IntToStr(I));
    M[High(M)] := LocalMsg('user', 'the last question');
    SetLength(M, 199);
    M[198] := LocalMsg('user', 'the last question');
    Check(H.Run(M, 0, 0, '', Text, St, Err), 'a long conversation');
    Check(E.LastPromptCount < 199, 'was cut to the window');
    CheckEq(Text, 'You said: the last question', 'and the last message was kept');
    Check(H.Status.LastDropped > 0, 'the status says how many were left out');

    { cancel }
    E.DelayMs := 20;
    SetLength(M, 1);
    M[0] := LocalMsg('user', 'one two three four five six seven eight nine ten eleven twelve');
    Check(H.BenchmarkAsync, 'benchmark starts');
    Sleep(60);
    H.Cancel;
    H.WaitIdle;
    S := H.Status;
    Check(not S.BenchRunning and not S.HasBench, 'a cancelled benchmark has no result');
    E.DelayMs := 0;
    Check(H.BenchmarkAsync, 'benchmark again');
    H.WaitIdle;
    S := H.Status;
    Check(S.HasBench and (S.BenchReplyTokens > 0) and (S.BenchError = ''), 'benchmark result');
    Check(S.State = lhReady, 'ready after the benchmark');

    { the engine raising }
    E.FailGenerate := 'out of memory';
    Check(not H.Run(M, 10, 0, '', Text, St, Err) and (Err = 'out of memory'), 'an engine error is reported');
    Check(H.Status.State = lhReady, 'and the model stays loaded');
    CheckEq(H.Status.Error, 'out of memory', 'the status has it');
    E.FailGenerate := '';

    H.UnloadAsync;
    H.WaitIdle;
    Check((H.Status.State = lhEmpty) and (E.Unloads = 1) and not E.Loaded, 'unloaded');

    E.FailLoad := 'unknown model architecture';
    Check(H.LoadAsync('/models/x.gguf', O), 'a load that will fail starts');
    H.WaitIdle;
    S := H.Status;
    Check((S.State = lhEmpty) and (S.Error = 'unknown model architecture'), 'a failed load says why');
    CheckEq(LocalHostStateText(S), 'Not loaded: unknown model architecture', 'failed text');
    E.FailLoad := '';
    E.LoadDelayMs := 100;
    Check(H.LoadAsync('/models/x.gguf', O), 'slow load starts');
    Check(not H.LoadAsync('/models/y.gguf', O), 'a second load is refused meanwhile');
    Check(H.Status.State = lhLoading, 'loading');
    H.WaitIdle;
    Check(H.Status.State = lhReady, 'loaded');
  finally
    H.Free;   { unloads }
  end;
end;

{ ---- the models folder ---- }

procedure Touch(const Path: string; Bytes: Integer);
var
  B: TBytes;
begin
  SetLength(B, Bytes);
  if Bytes > 0 then FillChar(B[0], Bytes, 65);
  WriteBytes(Path, B);
end;

procedure CopyFile_(const From_, To_: string);
var
  A, B: TFileStream;
begin
  A := TFileStream.Create(From_, fmOpenRead or fmShareDenyWrite);
  try
    B := TFileStream.Create(To_, fmCreate);
    try
      B.CopyFrom(A, A.Size);
    finally
      B.Free;
    end;
  finally
    A.Free;
  end;
end;

procedure TestFolder;
var
  Dir, Err: string;
  L: TLocalFiles;
begin
  Dir := TempDir('folder');
  CheckEq(Length(ListLocalModels(Dir)), 0, 'empty folder');
  CheckEq(Length(ListLocalModels(Dir + PathDelim + 'nope')), 0, 'no folder');
  Touch(Dir + PathDelim + 'b-model.gguf', 100);
  Touch(Dir + PathDelim + 'a-model.gguf', 50);
  Touch(Dir + PathDelim + 'notes.txt', 5);
  Touch(Dir + PathDelim + 's-00001-of-00003.gguf', 10);
  Touch(Dir + PathDelim + 's-00002-of-00003.gguf', 10);
  Touch(Dir + PathDelim + 's-00003-of-00003.gguf.part', 4);
  Touch(Dir + PathDelim + 'half.gguf.part', 7);
  L := ListLocalModels(Dir);
  CheckEq(Length(L), 4, 'four models: two files, one sharded, one half-downloaded');
  if Length(L) = 4 then
  begin
    CheckEq(L[0].FileName, 'a-model.gguf', 'sorted by name');
    Check(L[0].Complete and not L[0].Partial and (L[0].Bytes = 50), 'a whole file');
    CheckEq(L[2].FileName, 'half.gguf', 'a stopped download is listed');
    Check(not L[2].Complete and L[2].Partial and (L[2].Bytes = 7), 'as partial');
    CheckEq(L[3].FileName, 's-00001-of-00003.gguf', 'a sharded model under its first part');
    Check((L[3].Parts = 3) and not L[3].Complete and L[3].Partial and (L[3].Bytes = 24),
      'with what is there of it');
  end;
  Check(not DeleteLocalModel(Dir, '../a-model.gguf', Err), 'a path is not a file name');
  Check(not DeleteLocalModel(Dir, 'notes.txt', Err), 'only models are deleted');
  Check(FileExists(Dir + PathDelim + 'notes.txt'), 'and the file is still there');
  Check(DeleteLocalModel(Dir, 's-00001-of-00003.gguf', Err), 'deleting a sharded model');
  Check(not FileExists(Dir + PathDelim + 's-00002-of-00003.gguf') and
    not FileExists(Dir + PathDelim + 's-00003-of-00003.gguf.part'), 'takes every part and the .part');
  Check(DeleteLocalModel(Dir, 'half.gguf', Err), 'deleting a stopped download');
  CheckEq(Length(ListLocalModels(Dir)), 2, 'two left');
  CheckEq(ResumeOffset(0, 100), 0, 'resume: nothing there');
  CheckEq(ResumeOffset(40, 100), 40, 'resume: continue');
  CheckEq(ResumeOffset(100, 100), 100, 'resume: all there');
  CheckEq(ResumeOffset(140, 100), 0, 'resume: more than the file is of no use');
  CheckEq(ResumeOffset(40, 0), 40, 'resume: size unknown');
  Check(Pos('models', LocalDefaultModelsDir) > 0, 'default models folder');
  RemoveDirAll(Dir);
end;

{ ---- downloads, against the fake hub ---- }

function WaitDownload(D: TLocalDownload; TimeoutMs: Integer): TLocalDownloadStatus;
var
  Waited: Integer;
begin
  Waited := 0;
  while D.Busy and (Waited < TimeoutMs) do
  begin
    Sleep(20);
    Inc(Waited, 20);
  end;
  Result := D.Status;
end;

function FileBytesOf(const Path: string): Int64;
var
  FS: TFileStream;
begin
  if not FileExists(Path) then Exit(-1);
  FS := TFileStream.Create(Path, fmOpenRead or fmShareDenyNone);
  try
    Result := FS.Size;
  finally
    FS.Free;
  end;
end;

function FileSha(const Path: string): string;
var
  FS: TFileStream;
begin
  FS := TFileStream.Create(Path, fmOpenRead or fmShareDenyNone);
  try
    Result := Sha256OfStream(FS);
  finally
    FS.Free;
  end;
end;

procedure TestDownloads(const Hub: string);
var
  Dir, Tag, Body, Err: string;
  D: TLocalDownload;
  Q: TLocalHubQuery;
  S: TLocalDownloadStatus;
  Waited: Integer;
  Repos: TLocalHubRepos;
  Files: TLocalHubFiles;
  Whole: string;
begin
  Dir := TempDir('dl');
  D := TLocalDownload.Create(Hub, Dir);
  try
    Check(not D.Start('bad repo', 'x.gguf'), 'a bad repository does not start');
    Check(not D.Start('test/models', '../x.gguf'), 'a bad path does not start');

    { one file, hashed }
    Check(D.Start('test/models', 'tiny-Q4_K_M.gguf'), 'download starts');
    S := WaitDownload(D, 20000);
    Check(S.State = ldDone, 'download done: ' + S.Error);
    Check(S.Verified, 'and checked against its SHA-256');
    CheckEq(FileBytesOf(Dir + PathDelim + 'tiny-Q4_K_M.gguf'), 300000, 'the file is whole');
    Check(not FileExists(Dir + PathDelim + 'tiny-Q4_K_M.gguf.part'), 'no .part left');
    CheckEq(S.Done, S.Total, 'progress reached the total');
    Whole := FileSha(Dir + PathDelim + 'tiny-Q4_K_M.gguf');
    { again: nothing to fetch }
    Check(D.Start('test/models', 'tiny-Q4_K_M.gguf'), 'download again');
    S := WaitDownload(D, 20000);
    Check(S.State = ldDone, 'a file that is there is done at once');
    Check(S.Verified, 'and it was hashed again, not taken on its size');
    CheckEq(S.Done, S.Total, 'with the progress at the total');

    (* there, the right size, the wrong bytes: a damaged file, or another
       repository's file of the same name. It is replaced. *)
    Touch(Dir + PathDelim + 'tiny-Q4_K_M.gguf', 300000);
    Check(FileSha(Dir + PathDelim + 'tiny-Q4_K_M.gguf') <> Whole, 'a damaged file of the right size');
    Check(D.Start('test/models', 'tiny-Q4_K_M.gguf'), 'download over the damaged file');
    S := WaitDownload(D, 20000);
    Check(S.State = ldDone, 'done: ' + S.Error);
    Check(S.Verified, 'checked');
    CheckEq(FileSha(Dir + PathDelim + 'tiny-Q4_K_M.gguf'), Whole, 'the damaged file was replaced');

    (* gone-Q4_K_M.gguf is listed with its hash and cannot be fetched. A
       good copy on disk is kept, so nothing was downloaded; a damaged one
       is not accepted. *)
    CopyFile_(Dir + PathDelim + 'tiny-Q4_K_M.gguf', Dir + PathDelim + 'gone-Q4_K_M.gguf');
    Check(D.Start('test/models', 'gone-Q4_K_M.gguf'), 'a good file on disk');
    S := WaitDownload(D, 20000);
    Check((S.State = ldDone) and S.Verified, 'is kept, checked, without a download: ' + S.Error);
    CheckEq(FileSha(Dir + PathDelim + 'gone-Q4_K_M.gguf'), Whole, 'untouched');
    Touch(Dir + PathDelim + 'gone-Q4_K_M.gguf', 300000);
    Check(D.Start('test/models', 'gone-Q4_K_M.gguf'), 'a damaged file on disk');
    S := WaitDownload(D, 20000);
    Check(S.State = ldFailed, 'is not accepted when it cannot be replaced');
    Check(not FileExists(Dir + PathDelim + 'gone-Q4_K_M.gguf'), 'and is not left as a model');

    (* no hash listed: the size is all there is, and the status says so *)
    Check(D.Start('test/models', 'nohash-Q4_K_M.gguf'), 'no-hash download starts');
    S := WaitDownload(D, 20000);
    Check(S.State = ldDone, 'no-hash done: ' + S.Error);
    Check(not S.Verified, 'a file with no listed hash is not called checked');
    Check(Pos('not checked', LocalDownloadText(S)) > 0, 'and the status says so');
    CheckEq(FileSha(Dir + PathDelim + 'nohash-Q4_K_M.gguf'), Whole, 'the bytes are right all the same');
    Check(D.Start('test/models', 'nohash-Q4_K_M.gguf'), 'no-hash again');
    S := WaitDownload(D, 20000);
    Check((S.State = ldDone) and not S.Verified, 'there already: still not called checked');

    { stopped part-way, then continued with a Range request }
    Check(D.Start('test/models', 'slow-Q4_K_M.gguf'), 'slow download starts');
    Waited := 0;
    while (D.Status.Done < 60000) and (Waited < 15000) do
    begin
      Sleep(10);
      Inc(Waited, 10);
    end;
    D.Stop;
    S := D.Status;
    Check(S.State = ldStopped, 'stopped');
    Check(FileBytesOf(Dir + PathDelim + 'slow-Q4_K_M.gguf.part') > 0, 'what arrived is kept');
    Check(FileBytesOf(Dir + PathDelim + 'slow-Q4_K_M.gguf.part') < 300000, 'and it is not all of it');
    Check(not FileExists(Dir + PathDelim + 'slow-Q4_K_M.gguf'), 'the model is not there yet');
    Check(Pos('Download again to continue', LocalDownloadText(S)) > 0, 'the status says how to go on');
    Check(D.Start('test/models', 'slow-Q4_K_M.gguf'), 'continue');
    S := WaitDownload(D, 30000);
    Check(S.State = ldDone, 'continued to the end: ' + S.Error);
    CheckEq(FileBytesOf(Dir + PathDelim + 'slow-Q4_K_M.gguf'), 300000, 'whole after continuing');
    CheckEq(FileSha(Dir + PathDelim + 'slow-Q4_K_M.gguf'), Whole,
      'and the same bytes as a download in one go');

    { a server that ignores Range: the kept part is thrown away, not doubled }
    Touch(Dir + PathDelim + 'norange-Q4_K_M.gguf.part', 1000);
    Check(D.Start('test/models', 'norange-Q4_K_M.gguf'), 'no-range download starts');
    S := WaitDownload(D, 20000);
    Check(S.State = ldDone, 'a server without Range still ends well: ' + S.Error);
    CheckEq(FileSha(Dir + PathDelim + 'norange-Q4_K_M.gguf'), Whole, 'with the right bytes');

    { sharded }
    Check(D.Start('test/models', 'Q4/parts-00001-of-00003.gguf'), 'sharded download starts');
    S := WaitDownload(D, 20000);
    Check(S.State = ldDone, 'sharded done: ' + S.Error);
    CheckEq(S.Parts, 3, 'three parts');
    CheckEq(S.FileName, 'parts-00001-of-00003.gguf', 'the first part is the model');
    Check(FileExists(Dir + PathDelim + 'parts-00003-of-00003.gguf'), 'the parts lie flat, side by side');
    Check(not DirectoryExists(Dir + PathDelim + 'Q4'), 'no folder is made for them');

    { the hash does not match: the file is not kept }
    Check(D.Start('test/models', 'badhash-Q4_K_M.gguf'), 'bad-hash download starts');
    S := WaitDownload(D, 20000);
    Check(S.State = ldFailed, 'a wrong hash fails the download');
    Check(Pos('SHA-256', S.Error) > 0, 'and says so: ' + S.Error);
    Check(not FileExists(Dir + PathDelim + 'badhash-Q4_K_M.gguf') and
      not FileExists(Dir + PathDelim + 'badhash-Q4_K_M.gguf.part'), 'nothing of it is left');

    { listed, but the file is gone }
    Check(D.Start('test/models', 'gone-Q4_K_M.gguf'), 'missing-file download starts');
    S := WaitDownload(D, 20000);
    Check((S.State = ldFailed) and (Pos('not in the repository', S.Error) > 0),
      'a 404 is reported: ' + S.Error);
    Check(FileBytesOf(Dir + PathDelim + 'gone-Q4_K_M.gguf.part') <= 0, 'and no error page is kept as a model');
    { not listed at all }
    Check(D.Start('test/models', 'never-there.gguf'), 'unlisted download starts');
    S := WaitDownload(D, 20000);
    Check((S.State = ldFailed) and (Pos('is not in test/models', S.Error) > 0), 'not listed: ' + S.Error);
    Check(D.Start('test/nothing', 'x.gguf'), 'unknown repository starts');
    S := WaitDownload(D, 20000);
    Check((S.State = ldFailed) and (Pos('no such repository', S.Error) > 0), 'unknown repository: ' + S.Error);
  finally
    D.Free;
  end;

  Q := TLocalHubQuery.Create(Hub);
  try
    Check(not Q.Search('   '), 'an empty search does not start');
    Check(Q.Search('tiny'), 'search starts');
    Waited := 0;
    while not Q.Take(Tag, Body, Err) and (Waited < 10000) do
    begin
      Sleep(20);
      Inc(Waited, 20);
    end;
    CheckEq(Tag, 'search:tiny', 'the answer says what was asked');
    Repos := ParseHubSearch(Body);
    Check((Length(Repos) = 1) and (Repos[0].Id = 'test/models'), 'search result: ' + Err);
    Check(not Q.Take(Tag, Body, Err), 'an answer is taken once');
    Check(Q.Files('test/models'), 'file list starts');
    Waited := 0;
    while not Q.Take(Tag, Body, Err) and (Waited < 10000) do
    begin
      Sleep(20);
      Inc(Waited, 20);
    end;
    Files := ParseHubFiles(Body);
    Check(Length(Files) >= 5, 'file list: ' + Err);
    Check(Q.Files('test/nothing'), 'file list of nothing starts');
    Waited := 0;
    while not Q.Take(Tag, Body, Err) and (Waited < 10000) do
    begin
      Sleep(20);
      Inc(Waited, 20);
    end;
    Check((Body = '') and (Pos('not found', Err) > 0), 'not found: ' + Err);
  finally
    Q.Free;
  end;
  { only the hub: a download object pointed at the real one refuses another host }
  RemoveDirAll(Dir);
end;

var
  Hub: string;
begin
  TestCatalog;
  TestRecommend;
  TestChatFormats;
  TestHub;
  TestDlls;
  TestMemory;
  TestFit;
  TestRelay;
  TestSha;
  TestHost;
  TestFolder;
  Hub := GetEnvironmentVariable('PASCLAW_TEST_HUB');
  if Hub <> '' then
    TestDownloads(Hub)
  else
    WriteLn('  skip: downloads (PASCLAW_TEST_HUB is not set)');
  if Failures > 0 then
  begin
    WriteLn(Failures, ' failure(s)');
    Halt(1);
  end;
  WriteLn('local_models_tests: OK');
end.
