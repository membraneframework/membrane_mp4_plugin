defmodule Membrane.MP4.Demuxer.EditList do
  @moduledoc false

  require Membrane.Logger

  alias Membrane.MP4.Container

  @doc """
  Returns how many ticks of the track's timescale the demuxer has to add to a media timestamp
  of the track to get its presentation timestamp.
  """
  @spec offset(trak_boxes :: Container.t(), movie_timescale :: pos_integer()) :: integer()
  def offset(trak_boxes, movie_timescale) do
    {empty_edits, media_edits} =
      trak_boxes |> entries() |> Enum.split_while(&(&1.media_time == -1))

    case media_edits do
      [] when empty_edits == [] ->
        0

      [%{media_time: media_time, media_rate_integer: 1, media_rate_fraction: 0}] ->
        empty_duration = empty_edits |> Enum.map(& &1.segment_duration) |> Enum.sum()

        div(
          empty_duration * trak_boxes[:mdia].children[:mdhd].fields.timescale,
          movie_timescale
        ) - media_time

      _unsupported ->
        Membrane.Logger.warning(
          "Ignoring an edit list that is not empty edits followed by a single media edit with rate 1:#{inspect(empty_edits ++ media_edits)}"
        )

        0
    end
  end

  defp entries(trak_boxes) do
    with %{children: edts_boxes} <- trak_boxes[:edts],
         %{fields: %{entry_list: entry_list}} <- edts_boxes[:elst] do
      entry_list
    else
      nil -> []
    end
  end
end
