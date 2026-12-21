defmodule Membrane.MP4.Demuxer.EditListTest do
  use ExUnit.Case, async: true

  import ExUnit.CaptureLog

  alias Membrane.MP4.Container
  alias Membrane.MP4.Demuxer.{CMAF, EditList, ISOM}

  @isom_fixture "test/fixtures/isom/ref_aac_edit_list.mp4"
  @cmaf_fixture "test/fixtures/cmaf/aac_edit_list.mp4"

  # Both fixtures hold AAC at 44100 Hz with an edit list that skips 1024 priming samples.
  @priming_ms -1024 / 44_100 * 1000

  defp trak_boxes(entries) do
    [
      edts: %{children: [elst: %{fields: %{entry_list: entries}}]},
      mdia: %{children: [mdhd: %{fields: %{timescale: 48_000}}]}
    ]
  end

  defp media_edit(media_time, rate \\ 1) do
    %{
      segment_duration: 0,
      media_time: media_time,
      media_rate_integer: rate,
      media_rate_fraction: 0
    }
  end

  describe "offset/2" do
    test "is zero for a track without an edit list" do
      assert EditList.offset([mdia: %{children: []}], 1000) == 0
    end

    test "moves the media back by the media time of the only edit" do
      assert EditList.offset(trak_boxes([media_edit(2048)]), 1000) == -2048
    end

    test "moves the media forward by an empty edit, counted in the movie timescale" do
      empty_edit = %{media_edit(-1) | segment_duration: 500}

      assert EditList.offset(trak_boxes([empty_edit, media_edit(2048)]), 1000) == 24_000 - 2048
    end

    test "ignores edit lists it cannot express as a single shift" do
      for entries <- [[media_edit(0), media_edit(4800)], [media_edit(0, 2)]] do
        assert capture_log(fn -> assert EditList.offset(trak_boxes(entries), 1000) == 0 end) =~
                 "Ignoring an edit list"
      end
    end
  end

  test "ISOM engine shifts the timestamps by the edit list" do
    data = File.read!(@isom_fixture)
    engine = ISOM.Engine.new(fn start, size, state -> {binary_part(data, start, size), state} end)

    assert {:ok, %{pts: pts, dts: pts}, _engine} = ISOM.Engine.read_sample(engine, 1)
    assert pts == round(@priming_ms)
  end

  test "ISOM samples info shifts the timestamps by the edit list" do
    data = File.read!(@isom_fixture)
    {boxes, <<>>} = Container.parse!(data)

    {mdat_content_start, mdat} =
      Enum.reduce_while(boxes, 0, fn
        {:mdat, box}, position -> {:halt, {position + box.header_size, box}}
        {_name, box}, position -> {:cont, position + box.header_size + box.size}
      end)

    {[{buffer, 1} | _buffers], _rest, _samples_info} =
      boxes[:moov]
      |> ISOM.SamplesInfo.get_samples_info(mdat_content_start)
      |> ISOM.SamplesInfo.get_samples(mdat.content)

    assert buffer.pts == buffer.dts
    assert Membrane.Time.as_milliseconds(buffer.pts, :round) == round(@priming_ms)
  end

  test "CMAF engine shifts the timestamps by the edit list" do
    engine = CMAF.Engine.new() |> CMAF.Engine.feed!(File.read!(@cmaf_fixture))
    {:ok, samples_and_tracks_info, _engine} = CMAF.Engine.pop_samples_and_tracks_info(engine)

    assert [%{pts: pts, dts: pts}, %{pts: 0} | _samples] =
             Enum.reject(samples_and_tracks_info, &match?({:tracks_info, _info}, &1))

    assert pts == floor(@priming_ms)
  end
end
