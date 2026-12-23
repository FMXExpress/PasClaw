program local_models_tests;
(*
  Local models (docs/local-models.md): everything around the engine that is
  not llama.cpp itself, which is all Free Pascal can build of it.

    - the catalog: keys and files unique, every repository and path valid,
      every chat format one the bindings have, tiers and sizes sane, no
      model said to use tools;
    - chat formats: the file-name table from localpal, the order setting >
      catalog > file name > chatml, an unknown setting ignored;
    - Hugging Face: repository and path rules (no "..", no other host),
      URLs, shards split and listed, model ids, the search and file-list
      answers, hashes, a sharded model offered once;
    - the DLL folder: a PE header's machine and imports, what is missing
      and who needs it, 32-bit DLLs refused, the search order;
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
  GBS: array[0..11] of Integer = (0, 1, 2, 3, 4, 5, 6, 8, 16, 32, 64, 512);
  KEYS: array[0..11] of string = ('smollm135', 'smollm135', 'smollm135',
    'qwen0.5b', 'llama1b', 'qwen1.5b', 'qwen3b', 'qwen3b', 'qwen3b', 'qwen3b',
    'qwen3b', 'qwen3b');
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
  CheckEq(LocalCatalogRecommend(Round(5.4 * GB)), 'qwen1.5b', '5.4 GB');
  CheckEq(LocalCatalogRecommend(Round(5.6 * GB)), 'qwen3b', '5.6 GB');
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
      Check(not It.NewerThanRuntime and not It.FormatApprox, It.Key + ' loads with the released DLLs');
      Check(It.MinRamGB + 2 <= I, It.Key + ' leaves room at ' + IntToStr(I) + ' GB');
      Check(LocalCatalogFits(It, I * GB), It.Key + ' fits');
    end;
  end;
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
  Check(LocalCatalogCount >= 19, 'the catalog has localpal''s models');
  Low := 0;
  High_ := 0;
  Server := 0;
  for I := 0 to LocalCatalogCount - 1 do
  begin
    A := LocalCatalogItem(I);
    Check(ValidRepoId(A.RepoId), A.Key + ': repository id');
    Check(ValidRepoPath(A.FileName), A.Key + ': file path');
    Check(LocalChatFormatKnown(A.ChatFormat), A.Key + ': chat format is a named one');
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
    if A.Tier = ltLowEnd then Check(A.MinRamGB <= 8, A.Key + ': small tier fits 8 GB');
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
  CheckEq(Found.ChatFormat, 'chatml', 'SmolLM2 is chatml');
  Check(LocalCatalogFind('qwen122b', Found) and (Length(ShardPaths(Found.FileName)) = 3),
    'the 122B model has three parts');
  CheckEq(LocalCatalogSizeLine(LocalCatalogItem(0)),
    '101 MB download, needs about 1 GB of memory', 'size line');
  Check(LocalCatalogFind('gptoss', Found) and Found.FormatApprox and Found.NewerThanRuntime,
    'gpt-oss: format approximated, newer than the DLLs');
  Check(Pos('may not load', LocalCatalogBadges(Found)) > 0, 'the badge says it may not load');
  Check(Pos('nearest', LocalCatalogBadges(Found)) > 0, 'the badge says the format is the nearest');
  Check(LocalTierTitle(ltLowEnd) <> LocalTierTitle(ltHighEnd), 'tier titles');
end;

{ ---- chat formats ---- }

procedure TestChatFormats;
var
  Src: string;
  I: Integer;
begin
  CheckEq(GuessChatFormat('Qwen2.5-3B-Instruct-Q4_K_M.gguf'), 'qwen', 'qwen');
  CheckEq(GuessChatFormat('Llama-3.2-1B-Instruct-Q4_K_M.gguf'), 'llama-3', 'llama-3');
  CheckEq(GuessChatFormat('llama-2-7b-chat.Q4_K_M.gguf'), 'llama-2', 'llama-2');
  CheckEq(GuessChatFormat('gemma-2-2b-it-Q4_K_M.gguf'), 'gemma', 'gemma');
  CheckEq(GuessChatFormat('Gemmasutra-Mini-2B-v1-Q4_K_M.gguf'), 'gemma', 'gemmasutra is gemma');
  CheckEq(GuessChatFormat('SmolLM2-360M-Instruct-Q4_K_M.gguf'), 'chatml', 'smol is chatml');
  CheckEq(GuessChatFormat('Phi-3.5-mini-instruct-Q4_K_M.gguf'), 'zephyr', 'phi is zephyr');
  CheckEq(GuessChatFormat('tinyllama-1.1b-chat-v1.0.Q4_K_M.gguf'), 'zephyr', 'tinyllama is zephyr');
  CheckEq(GuessChatFormat('MistralLite.Q4.gguf'), 'mistrallite', 'mistrallite before mistral');
  CheckEq(GuessChatFormat('mistral-7b-instruct-v0.2.Q4_K_M.gguf'), 'mistral-instruct', 'mistral');
  CheckEq(GuessChatFormat('mixtral-8x7b.gguf'), 'mistral-instruct', 'mixtral');
  CheckEq(GuessChatFormat('vicuna-13b.gguf'), 'vicuna', 'vicuna');
  CheckEq(GuessChatFormat('sub/dir/GLM-4.7-UD-Q4_K_XL-00001-of-00005.gguf'), 'chatglm3', 'glm, with a folder');
  CheckEq(GuessChatFormat('mystery.gguf'), '', 'unknown name: no guess');
  { the folder must not decide: a qwen folder holding another model }
  CheckEq(GuessChatFormat('qwen/mystery.gguf'), '', 'the folder is not the name');

  CheckEq(ResolveChatFormat('', 'mystery.gguf', Src), 'chatml', 'default is chatml');
  CheckEq(Src, 'default', 'default source');
  CheckEq(ResolveChatFormat('', 'some-qwen-finetune.gguf', Src), 'qwen', 'guess');
  CheckEq(Src, 'file name', 'guess source');
  CheckEq(ResolveChatFormat('', 'Phi-3.5-mini-instruct-Q4_K_M.gguf', Src), 'zephyr', 'catalog');
  CheckEq(Src, 'catalog', 'catalog source');
  CheckEq(ResolveChatFormat('Llama-3', 'Qwen2.5-3B-Instruct-Q4_K_M.gguf', Src), 'llama-3',
    'the setting wins, any case');
  CheckEq(Src, 'setting', 'setting source');
  CheckEq(ResolveChatFormat('jinja', 'Qwen2.5-3B-Instruct-Q4_K_M.gguf', Src), 'qwen',
    'an unknown setting is ignored');
  CheckEq(Src, 'catalog', 'falls to the catalog');
  Check(LocalChatFormatCount >= 20, 'the named formats');
  for I := 0 to LocalChatFormatCount - 1 do
    Check(LocalChatFormatKnown(LocalChatFormatName(I)), 'known: ' + LocalChatFormatName(I));
  Check(not LocalChatFormatKnown(''), 'empty is not a format');
  Check(not LocalChatFormatKnown('chat-ml'), 'near miss is not a format');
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

(* A DLL as small as one can be and still name what it imports: headers,
   one section, the import table in it. Plus64 picks PE32+ or PE32. *)
function MakeDll(Machine: Word; Plus64: Boolean; const Imports: array of string): TBytes;
const
  PE = 64;
  RAW = $200;
  RVA = $1000;
var
  OptSize, Opt, Sec, Dirs, I, NameOfs, J: Integer;
begin
  SetLength(Result, RAW + $400);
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
  PutU32(Result, Sec + 8, $400);
  PutU32(Result, Sec + 12, RVA);
  PutU32(Result, Sec + 16, $400);
  PutU32(Result, Sec + 20, RAW);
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
  Dir, Dir2, Empty: string;
  C: TLocalDllCheck;
  Dirs: TLocalStrings;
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

  { a whole bundle, as the release has it }
  Dir := TempDir('dll-ok');
  WriteBytes(Dir + PathDelim + 'llama.dll', MakeDll($8664, True,
    ['ggml.dll', 'ggml-base.dll', 'KERNEL32.dll', 'MSVCP140.dll', 'api-ms-win-crt-heap-l1-1-0.dll']));
  WriteBytes(Dir + PathDelim + 'ggml.dll', MakeDll($8664, True,
    ['ggml-cpu.dll', 'ggml-rpc.dll', 'ggml-base.dll', 'KERNEL32.dll']));
  WriteBytes(Dir + PathDelim + 'ggml-base.dll', MakeDll($8664, True, ['KERNEL32.dll', 'VCRUNTIME140.dll']));
  WriteBytes(Dir + PathDelim + 'ggml-cpu.dll', MakeDll($8664, True, ['ggml-base.dll', 'VCOMP140.DLL']));
  WriteBytes(Dir + PathDelim + 'ggml-rpc.dll', MakeDll($8664, True, ['ggml-base.dll', 'WS2_32.dll']));
  C := CheckLlamaDir(Dir);
  Check(C.Ok, 'a whole bundle is accepted: ' + C.Message);
  Check(C.NeedsRuntime, 'it needs the C++ runtime');
  CheckEq(Length(C.Missing), 0, 'nothing missing');

  { the localpal README's list leaves ggml-rpc.dll out: say so by name }
  DeleteFile(Dir + PathDelim + 'ggml-rpc.dll');
  C := CheckLlamaDir(Dir);
  Check(not C.Ok and C.Present, 'a bundle short of one DLL is refused');
  Check((Length(C.Missing) = 1) and (C.Missing[0] = 'ggml-rpc.dll'), 'the missing one is named');
  Check(Pos('ggml-rpc.dll (needed by ggml.dll)', C.Message) > 0, 'and who needs it: ' + C.Message);
  DeleteFile(Dir + PathDelim + 'ggml.dll');
  C := CheckLlamaDir(Dir);
  Check(not C.Ok and (Length(C.Missing) >= 1) and (C.Missing[0] = 'ggml.dll'), 'ggml.dll missing');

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
  C := FindLlamaDir([Empty, Dir2]);
  Check(not C.Ok and C.Present and (C.Dir = Dir2), 'the diagnosis is of the folder that has llama.dll');
  C := FindLlamaDir([Empty]);
  Check(not C.Ok and (Pos(Empty, C.Message) > 0), 'not found: the folders tried are named');
  { now put the bundle right again and let the search find it past the others }
  WriteBytes(Dir + PathDelim + 'ggml.dll', MakeDll($8664, True, ['ggml-base.dll']));
  C := FindLlamaDir([Empty, Dir2, Dir]);
  Check(C.Ok and (C.Dir = Dir), 'the first complete folder wins');

  Check(LocalDllBundleCount = 4, 'four bundles');
  CheckEq(LocalDllBundleName(0), 'AVX2', 'AVX2 first');
  Check(Pos(LOCAL_DLL_RELEASES_URL, LocalDllHelpText) > 0, 'the help names the release page');
  Check(Pos('ggml-rpc.dll', LocalDllHelpText) > 0, 'the help names every DLL');
  RemoveDirAll(Dir);
  RemoveDirAll(Dir2);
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
    CheckEq(E.LoadedOptions.ChatFormat, 'chatml', 'an unknown format becomes chatml');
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
