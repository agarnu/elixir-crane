# SPDX-License-Identifier: AGPL-3.0-only
# Copyright (C) 2026 the elixir-crane authors. Additional terms under section 7 apply: see NOTICE.

defmodule Crane.Channels.Telegram.MediaTest do
  use ExUnit.Case, async: true

  alias Crane.Channels.Telegram.Media

  test "extract: text-only message has no attachments" do
    assert [] = Media.extract(%{text: "hello"})
  end

  test "extract: photo picks the largest size" do
    msg = %{
      photo: [
        %{file_id: "small", file_size: 1_000},
        %{file_id: "big", file_size: 50_000},
        %{file_id: "mid", file_size: 20_000}
      ]
    }

    assert [%{kind: :photo, file_id: "big", mime: "image/jpeg"}] = Media.extract(msg)
  end

  test "extract: document carries mime + filename" do
    msg = %{document: %{file_id: "d1", mime_type: "text/plain", file_name: "notes.txt"}}

    assert [%{kind: :document, file_id: "d1", mime: "text/plain", filename: "notes.txt"}] =
             Media.extract(msg)
  end

  test "extract: voice/audio/video surface as unsupported, not dropped" do
    msg = %{voice: %{file_id: "v"}, video: %{file_id: "vid"}}
    kinds = Media.extract(msg)

    assert length(kinds) == 2
    assert Enum.all?(kinds, &(&1.kind == :unsupported))
    notes = Enum.map(kinds, & &1.note)
    assert "a voice message" in notes
    assert "a video" in notes
  end

  test "extract: photo AND document in one message yields both" do
    msg = %{
      photo: [%{file_id: "p", file_size: 10}],
      document: %{file_id: "d", mime_type: "application/pdf", file_name: "a.pdf"}
    }

    kinds = Media.extract(msg) |> Enum.map(& &1.kind)
    assert :photo in kinds
    assert :document in kinds
  end

  defp tmp_inbox(ctx_name) do
    dir =
      Path.join(System.tmp_dir!(), "media-test-#{ctx_name}-#{System.unique_integer([:positive])}")

    old = Application.get_env(:crane, :channel_inbox_path)
    Application.put_env(:crane, :channel_inbox_path, dir)

    on_exit(fn ->
      if old,
        do: Application.put_env(:crane, :channel_inbox_path, old),
        else: Application.delete_env(:crane, :channel_inbox_path)

      File.rm_rf(dir)
    end)

    dir
  end

  test "download: happy path writes to inbox and returns normalized map" do
    dir = tmp_inbox("happy")

    att = %{kind: :document, file_id: "d1", mime: "text/plain", filename: "notes.txt"}

    result =
      Media.download(att, "telegram",
        get_file_fn: fn "d1" -> {:ok, %{file_path: "documents/file_1.txt", file_size: 5}} end,
        fetch_fn: fn url ->
          assert url =~ "documents/file_1.txt"
          {:ok, "hello"}
        end
      )

    assert %{kind: :document, path: path, mime: "text/plain", filename: "notes.txt"} = result
    assert String.starts_with?(path, Path.join(dir, "telegram"))
    assert File.read!(path) == "hello"
  end

  test "download: sanitizes hostile filenames" do
    tmp_inbox("sanitize")

    att = %{kind: :document, file_id: "d2", mime: "text/plain", filename: "../../etc/passwd"}

    result =
      Media.download(att, "telegram",
        get_file_fn: fn _ -> {:ok, %{file_path: "documents/x", file_size: 1}} end,
        fetch_fn: fn _ -> {:ok, "x"} end
      )

    assert %{kind: :document, path: path} = result
    refute path =~ ".."
    assert Path.basename(path) =~ "passwd"
  end

  test "download: oversized file is refused as unsupported" do
    att = %{kind: :photo, file_id: "p1", mime: "image/jpeg", filename: nil}

    result =
      Media.download(att, "telegram",
        get_file_fn: fn _ -> {:ok, %{file_path: "photos/big.jpg", file_size: 99_999_999}} end,
        fetch_fn: fn _ -> flunk("must not fetch an oversized file") end
      )

    assert %{kind: :unsupported, note: note} = result
    assert note =~ "too_large"
  end

  test "download: fetch failure becomes explicit unsupported, not a crash" do
    att = %{kind: :photo, file_id: "p2", mime: "image/jpeg", filename: nil}

    result =
      Media.download(att, "telegram",
        get_file_fn: fn _ -> {:ok, %{file_path: "photos/a.jpg", file_size: 10}} end,
        fetch_fn: fn _ -> {:error, :timeout} end
      )

    assert %{kind: :unsupported, note: note} = result
    assert note =~ "download failed"
  end

  test "download: unsupported attachments pass through untouched" do
    att = %{kind: :unsupported, note: "a sticker", path: nil, mime: nil, filename: nil}
    assert ^att = Media.download(att, "telegram")
  end
end
