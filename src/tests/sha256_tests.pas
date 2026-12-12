program sha256_tests;
{ SHA256Bytes and HMACSHA256 (PasClaw.Crypto.HMAC) against the published
  test vectors: FIPS 180-4's examples and RFC 4231's HMAC cases. The words
  were LongWord, which Delphi for Linux makes 64 bits wide, and there every
  digest came out wrong; FPC keeps LongWord at 32 bits, so this passes
  either way under FPC -- `pasclaw update`'s digest check, run with a
  Delphi Linux build against test-update-e2e, is what caught it. }
{$IFDEF FPC}{$MODE DELPHI}{$ENDIF}
{$APPTYPE CONSOLE}
uses
  SysUtils, PasClaw.Crypto.HMAC;

var
  Fails: Integer = 0;

procedure Check(const What, Got, Want: string);
begin
  if Got = Want then
    WriteLn('  ok: ' + What)
  else
  begin
    WriteLn('FAIL: ' + What + ' = ' + Got + ', want ' + Want);
    Inc(Fails);
  end;
end;

function Rep(const S: string; N: Integer): TBytes;
var
  i: Integer;
  B: TBytes;
begin
  B := StringToBytes(S);
  SetLength(Result, Length(B) * N);
  for i := 0 to N - 1 do
    Move(B[0], Result[i * Length(B)], Length(B));
end;

function Bytes(Value: Byte; N: Integer): TBytes;
begin
  SetLength(Result, N);
  if N > 0 then FillChar(Result[0], N, Value);
end;

function Sha(const B: TBytes): string;
begin
  Result := BytesToHexLower(SHA256Bytes(B));
end;

begin
  Check('sha256("")', Sha(nil),
    'e3b0c44298fc1c149afbf4c8996fb92427ae41e4649b934ca495991b7852b855');
  Check('sha256("abc")', Sha(StringToBytes('abc')),
    'ba7816bf8f01cfea414140de5dae2223b00361a396177a9cb410ff61f20015ad');
  Check('sha256(448-bit message)',
    Sha(StringToBytes('abcdbcdecdefdefgefghfghighijhijkijkljklmklmnlmnomnopnopq')),
    '248d6a61d20638b8e5c026930c3e6039a33ce45964ff2167f6ecedd419db06c1');
  { Two blocks after padding, and many blocks. }
  Check('sha256(55 x "a")', Sha(Rep('a', 55)),
    '9f4390f8d30c2dd92ec9f095b65e2b9ae9b0a925a5258e241c9f1e910f734318');
  Check('sha256(56 x "a")', Sha(Rep('a', 56)),
    'b35439a4ac6f0948b6d6f9e3c6af0f5f590ce20f1bde7090ef7970686ec6738a');
  Check('sha256(1,000,000 x "a")', Sha(Rep('a', 1000000)),
    'cdc76e5c9914fb9281a1c7e284d73e67f1809a48a497200e046d39ccc7112cd0');

  { RFC 4231 test cases 1, 2 and 6 (a key longer than a block). }
  Check('hmac case 1', HMACSHA256HexLower(Bytes($0b, 20), StringToBytes('Hi There')),
    'b0344c61d8db38535ca8afceaf0bf12b881dc200c9833da726e9376c2e32cff7');
  Check('hmac case 2', HMACSHA256HexLower(StringToBytes('Jefe'),
                         StringToBytes('what do ya want for nothing?')),
    '5bdcc146bf60754e6a042426089575c75a003f089d2739839dec58b964ec3843');
  Check('hmac case 6', HMACSHA256HexLower(Bytes($aa, 131),
                         StringToBytes('Test Using Larger Than Block-Size Key - Hash Key First')),
    '60e431591ee0b67f0d8a26aacbf5b77f8e0bc6213728c5140546040f0ee37f54');

  if Fails > 0 then
  begin
    WriteLn(Format('sha256_tests: %d failed', [Fails]));
    Halt(1);
  end;
  WriteLn('sha256_tests: OK');
end.
