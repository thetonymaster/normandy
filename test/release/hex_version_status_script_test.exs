defmodule Normandy.Release.HexVersionStatusScriptTest do
  @moduledoc """
  `.github/scripts/hex-version-status.sh` tells the Release workflow whether Hex.pm already
  has a version: a 200 is `on_hex=true`, a 404 `on_hex=false`, and any other answer or a
  failed request fails the step, so an outage never reads as "missing". A stub `curl` on
  `PATH` plays Hex.
  """
  use ExUnit.Case, async: true

  @moduletag :tmp_dir
  @script Path.expand("../../.github/scripts/hex-version-status.sh", __DIR__)

  defp run(dir, version, http_code, curl_exit \\ 0) do
    stub = Path.join(dir, "curl")
    args = Path.join(dir, "curl.args")

    File.write!(stub, """
    #!/bin/sh
    printf '%s\\n' "$@" > "#{args}"
    printf '%s' "$CURL_STUB_CODE"
    exit "$CURL_STUB_EXIT"
    """)

    File.chmod!(stub, 0o755)

    {out, status} =
      System.cmd("bash", [@script, version],
        env: [
          {"PATH", dir <> ":" <> System.fetch_env!("PATH")},
          {"CURL_STUB_CODE", http_code},
          {"CURL_STUB_EXIT", Integer.to_string(curl_exit)}
        ],
        stderr_to_stdout: true
      )

    {String.split(out, "\n", trim: true), status, File.read!(args)}
  end

  test "a 200 means Hex has the version; the leading v is dropped", %{tmp_dir: dir} do
    {lines, status, args} = run(dir, "v2.5.3", "200")

    assert status == 0
    assert "on_hex=true" in lines
    assert args =~ "https://hex.pm/api/packages/normandy/releases/2.5.3\n"
  end

  test "a 404 means Hex does not have it", %{tmp_dir: dir} do
    {lines, status, _} = run(dir, "2.5.4", "404")

    assert status == 0
    assert "on_hex=false" in lines
  end

  test "any other answer fails instead of reading as missing", %{tmp_dir: dir} do
    {lines, status, _} = run(dir, "2.5.4", "503")

    assert status == 1
    refute Enum.any?(lines, &String.starts_with?(&1, "on_hex="))
  end

  test "a failed request fails the step", %{tmp_dir: dir} do
    {lines, status, _} = run(dir, "2.5.4", "000", 6)

    assert status == 1
    assert Enum.any?(lines, &(&1 =~ "Could not reach Hex.pm"))
    refute Enum.any?(lines, &String.starts_with?(&1, "on_hex="))
  end
end
