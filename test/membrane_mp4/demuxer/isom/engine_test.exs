defmodule Membrane.MP4.Demuxer.ISOM.EngineTest do
  use ExUnit.Case, async: true

  alias Membrane.MP4.Demuxer.ISOM.Engine

  @fixture "test/fixtures/isom/ref_two_tracks.mp4"

  defp new_engine() do
    data = File.read!(@fixture)

    Engine.new(fn start, size, state ->
      {binary_part(data, start, min(size, byte_size(data) - start)), state}
    end)
  end

  defp read_all(engine, track_id) do
    Stream.unfold(engine, fn engine ->
      case Engine.read_sample(engine, track_id) do
        :end_of_stream -> nil
        {:ok, sample, engine} -> {sample, engine}
      end
    end)
    |> Enum.to_list()
  end

  test "reads every sample of every track in decoding order" do
    engine = new_engine()

    for {track_id, table} <- Engine.get_tracks_info(engine) do
      samples = read_all(engine, track_id)
      assert length(samples) == Enum.count(table.sample_sizes)
      assert Enum.map(samples, &byte_size(&1.payload)) == Enum.to_list(table.sample_sizes)
      dts = Enum.map(samples, & &1.dts)
      assert dts == Enum.sort(dts)
      assert Enum.all?(samples, &(&1.pts >= &1.dts))
    end
  end

  test "seeking moves the cursor to the first sample with dts at or after the timestamp" do
    engine = new_engine()

    for track_id <- Map.keys(Engine.get_tracks_info(engine)) do
      all = read_all(engine, track_id)
      target = Enum.at(all, div(length(all), 2)).dts + 1
      expected = Enum.drop_while(all, &(&1.dts < target))

      sought = engine |> Engine.seek_in_samples(track_id, target) |> read_all(track_id)
      assert sought == expected
    end
  end

  describe "QuickTime movie" do
    for {file, video} <- [
          {"quicktime_h264.mov", Membrane.H264},
          {"quicktime_hevc.mov", Membrane.H265}
        ] do
      test "#{file} has readable video and audio, and its metadata track has no format" do
        data = File.read!("test/fixtures/isom/#{unquote(file)}")

        engine =
          Engine.new(fn start, size, state ->
            {binary_part(data, start, min(size, byte_size(data) - start)), state}
          end)

        assert %{1 => video, 2 => audio, 3 => metadata} = Engine.get_tracks_info(engine)

        assert %unquote(video){width: 1920, height: 1080} = video.sample_description
        assert %Membrane.AAC{sample_rate: 44_100, channels: 1} = audio.sample_description
        assert {:esds, <<3, _rest::binary>>} = audio.sample_description.config
        assert metadata.sample_description == nil

        frames = read_all(engine, 1)
        assert length(frames) == 60

        # frames are 33 ms apart, so an offset read as unsigned would be far off
        assert Enum.all?(frames, &(abs(&1.pts - &1.dts) < 200))
        assert frames |> Enum.map(& &1.pts) |> Enum.uniq() |> length() == 60

        # each payload is made of whole length-prefixed NAL units
        assert Enum.all?(frames, &whole_nal_units?(&1.payload))
        assert Enum.count(read_all(engine, 2)) == Enum.count(audio.sample_sizes)
      end
    end

    defp whole_nal_units?(<<>>), do: true

    defp whole_nal_units?(<<size::32, _nal::binary-size(size), rest::binary>>),
      do: whole_nal_units?(rest)

    defp whole_nal_units?(_other), do: false
  end
end
