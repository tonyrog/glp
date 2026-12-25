%%% @author Tony Rogvall <tony@rogvall.se>
%%% @copyright (C) 2026, Tony Rogvall
%%% @doc
%%%    STL 
%%% @end
%%% Created : 25 Dec 2026 by Tony Rogvall <tony@rogvall.se>

-module(e3d_stl).

-include("e3d.hrl").
-include("e3d_image.hrl").

-export([import/1]).

import(Filename) ->
    case file:read_file(Filename) of
	{ok,<<"solid", Bin/binary>>} ->
	    {Vs,Fs} = read_stl_ascii(Bin),
	    Res = import(Vs,Fs),
	    Res;
	{ok,Bin} ->
	    {Vs,Fs} = read_stl(Bin),
	    Res = import(Vs,Fs),
	    Res;
	{error,Reason} ->
	    {error,file:format_error(Reason)}
    end.

import(Vs,Fs) ->
    Efs = faces_to_e3dfaces(Fs),
    Mesh = #e3d_mesh{type=polygon,vs=Vs,fs=Efs},
    Obj = #e3d_object{name="STL object",obj=Mesh},
    {ok, #e3d_file{objs=[Obj]}}.

read_stl_ascii(Data) ->
    RawTriangles = case re:run(Data, "facet normal\\s+\\S+\\s+\\S+\\s+\\S+\\s+"
				     "outer loop\\s+"
				     "vertex\\s+(\\S+)\\s+(\\S+)\\s+(\\S+)\\s+"
				     "vertex\\s+(\\S+)\\s+(\\S+)\\s+(\\S+)\\s+"
				     "vertex\\s+(\\S+)\\s+(\\S+)\\s+(\\S+)\\s+"
				     "endloop\\s+"
				     "endfacet",
			       [global,{capture,all_but_first,list}]) of
			{match, Triangles} ->
			    lists:map(fun([X1,Y1,Z1,X2,Y2,Z2,X3,Y3,Z3]) ->
					    [{str2float(X1), str2float(Y1), str2float(Z1)},
					     {str2float(X2), str2float(Y2), str2float(Z2)},
					     {str2float(X3), str2float(Y3), str2float(Z3)}]
				      end, Triangles);
			_ ->
			    []
		   end,
    e3d_util:raw_to_indexed(RawTriangles).

str2float(Str) ->
    wings_util:string_to_float(Str).

read_stl(Data) ->
    <<Header:80/binary, NumFs:32/little, Rest/binary>> = Data,
    print_header(Header),
    Raw_Triangles = read_raw_triangles(Rest),
    {Vs,Fs} = e3d_util:raw_to_indexed(Raw_Triangles),
    NumFs = length(Fs), % Assertion.
    {Vs,Fs}.

print_header(Header) ->
    Head1 = binary_to_list(Header),
    Head2 = [Char || Char <- Head1, Char>0, Char<127],
    io:fwrite("~s\n", [Head2]).

read_raw_triangles(<<>>) -> [];
read_raw_triangles(Data) ->
    <<_:12/binary, % Face Normal
    X1:32/float-little, Y1:32/float-little, Z1:32/float-little,
    X2:32/float-little, Y2:32/float-little, Z2:32/float-little,
    X3:32/float-little, Y3:32/float-little, Z3:32/float-little,
    _:2/binary, % Padding
    Rest/binary>> = Data,
    [[{X1,Y1,Z1},{X2,Y2,Z2},{X3,Y3,Z3}] | read_raw_triangles(Rest)].

faces_to_e3dfaces(Faces) ->
    [#e3d_face{vs=Face} || Face <- Faces].

