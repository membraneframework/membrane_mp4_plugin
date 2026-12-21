defmodule Membrane.MP4.Demuxer.CMAF.SamplesInfo do
  @moduledoc false

  alias Membrane.MP4.Demuxer.EditList
  alias Membrane.MP4.MovieBox.SampleTableBox
  alias Membrane.StreamFormat

  @type sample_description :: %{
          duration: non_neg_integer(),
          ts: non_neg_integer(),
          size: non_neg_integer(),
          composition_offset: non_neg_integer(),
          offset: non_neg_integer(),
          track_id: non_neg_integer(),
          count: non_neg_integer()
        }

  @spec read_moov(moov_box :: map()) ::
          {stream_formats :: %{(track_id :: non_neg_integer()) => StreamFormat.t() | nil},
           timescales :: %{(track_id :: non_neg_integer()) => timescale :: pos_integer()},
           edit_offsets :: %{(track_id :: non_neg_integer()) => edit_offset :: integer()}}
  def read_moov(%{children: boxes}) do
    tracks =
      boxes
      |> Enum.filter(fn {type, _content} -> type == :trak end)
      |> Enum.into(%{}, fn {:trak, %{children: boxes}} ->
        {boxes[:tkhd].fields.track_id, boxes}
      end)

    tracks_info =
      Map.new(tracks, fn {track_id, boxes} ->
        sample_table =
          SampleTableBox.unpack(
            boxes[:mdia].children[:minf].children[:stbl],
            boxes[:mdia].children[:mdhd].fields.timescale
          )

        {track_id, sample_table.sample_description}
      end)

    timescales =
      Map.new(tracks, fn {track_id, boxes} ->
        {track_id, boxes[:mdia].children[:mdhd].fields.timescale}
      end)

    edit_offsets =
      Map.new(tracks, fn {track_id, track_boxes} ->
        {track_id, EditList.offset(track_boxes, boxes[:mvhd].fields.timescale)}
      end)

    {tracks_info, timescales, edit_offsets}
  end

  @spec get_samples_info(moof_box :: map()) :: [sample_description()]
  def get_samples_info(%{children: boxes}) do
    boxes
    |> Enum.filter(fn {type, _content} -> type == :traf end)
    |> Enum.map(fn {:traf, box} -> box end)
    |> Enum.flat_map(&handle_traf/1)
    |> Enum.sort_by(& &1.offset)
  end

  defp handle_traf(traf_box) do
    track_description = %{
      track_id: traf_box.children[:tfhd].fields.track_id,
      base_data_offset: traf_box.children[:tfhd].fields[:base_data_offset] || 0,
      default_sample_duration: traf_box.children[:tfhd].fields[:default_sample_duration] || 0,
      default_sample_size: traf_box.children[:tfhd].fields[:default_sample_size],
      base_media_decode_time: traf_box.children[:tfdt].fields.base_media_decode_time || 0
    }

    {samples, _ts_acc} =
      Enum.filter(traf_box.children, fn {box_name, _box} -> box_name == :trun end)
      |> Enum.flat_map_reduce(track_description.base_media_decode_time, fn {:trun, trun_box},
                                                                           ts_acc ->
        {samples, {_size_acc, new_ts_acc}} =
          handle_trun(
            trun_box,
            ts_acc,
            track_description
          )

        {samples, new_ts_acc}
      end)

    samples
  end

  defp handle_trun(
         %{fields: %{samples: [], sample_count: count}},
         _ts_acc,
         %{default_sample_size: size}
       )
       when count > 0 and (is_nil(size) or size <= 0) do
    raise "Malformed trun: #{count} samples declared with sample size #{inspect(size)}"
  end

  defp handle_trun(%{fields: %{samples: [], sample_count: 0} = fields}, ts_acc, track_description) do
    {[], {track_description.base_data_offset + fields.data_offset, ts_acc}}
  end

  defp handle_trun(%{fields: %{samples: []} = fields}, ts_acc, track_description) do
    count = fields.sample_count
    offset = track_description.base_data_offset + fields.data_offset
    size = track_description.default_sample_size
    duration = track_description.default_sample_duration

    run = %{
      offset: offset,
      ts: ts_acc,
      count: count,
      size: size,
      duration: duration,
      composition_offset: 0,
      track_id: track_description.track_id
    }

    {[run], {offset + count * size, ts_acc + count * duration}}
  end

  defp handle_trun(
         trun_box,
         ts_acc,
         track_description
       ) do
    Enum.map_reduce(
      trun_box.fields.samples,
      {track_description.base_data_offset + trun_box.fields.data_offset, ts_acc},
      fn sample, {size_acc, ts_acc} ->
        size = sample[:sample_size] || track_description.default_sample_size
        duration = sample[:sample_duration] || track_description.default_sample_duration

        {%{
           duration: duration,
           ts: ts_acc,
           size: size,
           composition_offset: sample[:sample_composition_time_offset] || 0,
           offset: size_acc,
           track_id: track_description.track_id,
           count: 1
         }, {size_acc + size, ts_acc + duration}}
      end
    )
  end
end
